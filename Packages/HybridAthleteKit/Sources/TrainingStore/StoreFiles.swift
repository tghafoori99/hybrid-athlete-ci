import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// F3-05: where the store's files are, so a restore can put another store in place without ever touching
// the files of the one it replaces.
//
//   hybrid.sqlite            the store of every install until its first restore
//   store-<epoch>/           a restored store, also called hybrid.sqlite
//   current.json             which of them is in use, and which were; absent until the first restore
//   unsettled                there while it is not known that the last switch is on permanent storage
//   work/                    plain copies while a backup or restore runs
//
// A restore writes the new store beside the old one and then replaces `current.json` with one rename.
// A stop at any moment leaves either the old store in use or the new one, each whole. If it is not known
// which of the two a power failure would leave, the next launch settles it before it opens either.
//
// Only a folder that still has the mark of a store being made, or that is empty, is ever deleted. The mark
// goes, durably, before the switch is tried. So what `current.json` says, or that it is gone, never makes a
// store one to delete.

/// A store that is here and not in use. It stays on the phone and can be put back.
public struct KeptStore: Codable, Equatable, Sendable, Identifiable {
    let name: String
    public let replacedAtMs: Int64

    public var id: String { name }
}

/// What is known after a switch.
public enum RestoreResult: Equatable, Sendable {
    case restored
    /// The switch was made, but not known to be on permanent storage. Both stores are whole; the next
    /// launch settles which one is in use.
    case unknown
}

/// The moments at which tests make a backup or a restore fail, or look at the files as a sudden stop
/// would leave them.
enum BackupStep: String, CaseIterable, Sendable {
    // Backup.
    case backupCopied, backupCleaned, backupCopiedClean, backupSealed
    // Restore, until the owner confirms.
    case restoreOpened, restoreWritten, restoreChecked, restoreUpgraded, restoreTried
    // Restore, after that, until the switch.
    case installFolderMade, installMoved, installFlushed, installListWritten, installReady
    // The switch was made: before and after it is on permanent storage.
    case switchMade, switched
    // At launch, before an unknown switch is settled.
    case settling

    static let backup: [BackupStep] = [.backupCopied, .backupCleaned, .backupCopiedClean, .backupSealed]
    static let prepare: [BackupStep] = [.restoreOpened, .restoreWritten, .restoreChecked, .restoreUpgraded, .restoreTried]
    static let install: [BackupStep] = [.installFolderMade, .installMoved, .installFlushed, .installListWritten, .installReady]
}

/// The calls to the system that a test makes fail. Both flushes give -1, with `errno` set, when they fail.
struct FileCalls: Sendable {
    /// Puts what was written to the file, and everything the drive still buffers, on permanent storage.
    var fullFlush: @Sendable (Int32) -> Int32 = { descriptor in WALFlusher.systemSync(descriptor) }
    /// Hands what was written to the drive.
    var flush: @Sendable (Int32) -> Int32 = { descriptor in fsync(descriptor) }
    var removeCopy: @Sendable (URL) throws -> Void = { url in try FileManager.default.removeItem(at: url) }
    /// F5-04c: makes the draft of a `DurableFile`.
    var writeFile: @Sendable (Data, URL) throws -> Void = { data, url in try data.write(to: url) }
    /// F5-04c: removes one name from its folder. 0, or the system's error.
    var removeFile: @Sendable (URL) -> Int32 = { url in unlink(url.path) == 0 ? 0 : errno }
    var list: @Sendable (URL) throws -> [String] = { url in try FileManager.default.contentsOfDirectory(atPath: url.path) }
    /// Another switch is being made, and this one waits for it.
    var waits: @Sendable () -> Void = {}
}

/// Held while the store in use is looked at and switched.
final class SwitchLock: @unchecked Sendable {
    private let inner = NSLock()

    func lock(waiting: () -> Void) {
        guard !inner.try() else { return }
        waiting()
        inner.lock()
    }

    func unlock() { inner.unlock() }
}

/// The folders with plain copies that this process still works with. Any other one is a leftover.
private final class PlainCopies: @unchecked Sendable {
    static let shared = PlainCopies()
    private let lock = NSLock()
    private var active: Set<String> = []

    func make(_ url: URL, _ body: () throws -> Void) rethrows {
        lock.lock()
        defer { lock.unlock() }
        try body()
        active.insert(url.path)
    }

    func end(_ url: URL) {
        lock.lock()
        active.remove(url.path)
        lock.unlock()
    }

    /// Nothing is made or ended while `body` runs.
    func sweep(_ body: (Set<String>) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(active)
    }
}

extension PreparedRestore {
    /// The owner said no, or nobody waits for it any more: its plain copy goes. By its own path, so it needs
    /// nothing that could fail first. If the copy cannot be removed now, it is a leftover from here on.
    public func discard() {
        PlainCopies.shared.end(work)
        try? FileManager.default.removeItem(at: work)
    }
}

public struct StoreFiles: Sendable {
    struct Record: Codable, Equatable {
        var format = 1
        var current: String
        /// Newest first.
        var kept: [KeptStore]
    }

    static let originalName = "original"
    static let databaseName = "hybrid.sqlite"
    private static let prefix = "store-"

    let folder: URL
    /// The largest backup that is made or opened.
    let largestFile: Int
    /// Test seams; the apps never set them.
    let calls: FileCalls
    let atStep: @Sendable (BackupStep) throws -> Void

    /// From the look at what is in use until the clean-up, one switch at a time. One lock for all stores:
    /// an app has one.
    static let switching = SwitchLock()

    /// `folder` must exist and have the store's file protection.
    public init(folder: URL) {
        self.init(folder: folder, atStep: { _ in })
    }

    init(
        folder: URL, largestFile: Int = BackupFile.largest, calls: FileCalls = FileCalls(),
        atStep: @escaping @Sendable (BackupStep) throws -> Void
    ) {
        self.folder = folder
        self.largestFile = largestFile
        self.calls = calls
        self.atStep = atStep
    }

    var recordURL: URL { folder.appendingPathComponent("current.json") }
    var unsettledURL: URL { folder.appendingPathComponent("unsettled") }
    var workURL: URL { folder.appendingPathComponent("work", isDirectory: true) }

    func databaseURL(_ name: String) -> URL {
        let place = name == Self.originalName ? folder : folder.appendingPathComponent(name, isDirectory: true)
        return place.appendingPathComponent(Self.databaseName)
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private static func isValid(_ name: String) -> Bool {
        name == originalName || epoch(of: name) != nil
    }

    /// The epoch of a restored store, also when its file cannot be read.
    static func epoch(of name: String) -> UUID? {
        name.hasPrefix(prefix) ? UUID(uuidString: String(name.dropFirst(prefix.count))) : nil
    }

    /// The folders of restored stores, in use or not.
    private func storeFolders() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { name -> Bool in name != Self.originalName && Self.isValid(name) }
            .map { name -> URL in folder.appendingPathComponent(name, isDirectory: true) }
    }

    /// In a restored store's folder while the store is being made.
    private static func mark(_ place: URL) -> URL { place.appendingPathComponent("not-in-use") }

    /// No switch to it was ever tried: marked, or a stop came before the mark and so before anything else.
    private static func isUnused(_ place: URL) -> Bool {
        if exists(mark(place)) { return true }
        guard let content = try? FileManager.default.contentsOfDirectory(atPath: place.path) else { return false }
        return content.isEmpty
    }

    /// Every store here that is or may have been in use.
    func storeNames() throws -> [String] {
        let restored = try storeFolders()
            .filter { place -> Bool in !Self.isUnused(place) }
            .map { place -> String in place.lastPathComponent }
        return ([Self.originalName] + restored).filter { name -> Bool in Self.exists(databaseURL(name)) }
    }

    /// Throws `corruptRecord` when `current.json` makes no sense (a store twice in it, too), or is gone while
    /// a restored store is here: guessing could open a store that was replaced, or make an empty one.
    func record() throws -> Record {
        guard Self.exists(recordURL) else {
            if Self.exists(folder) {
                guard try storeFolders().allSatisfy({ place -> Bool in Self.isUnused(place) }) else {
                    throw StoreError.corruptRecord("current.json")
                }
            }
            return Record(current: Self.originalName, kept: [])
        }
        // A file that cannot be read now (the phone is locked) is not a damaged one.
        let data = try Data(contentsOf: recordURL)
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.format == 1,
              Self.isValid(record.current), record.kept.allSatisfy({ kept -> Bool in Self.isValid(kept.name) }),
              Set(record.kept.map { kept -> String in kept.name } + [record.current]).count == record.kept.count + 1
        else { throw StoreError.corruptRecord("current.json") }
        return record
    }

    /// The same, and nil when it is damaged or lost.
    func recordIfWhole() throws -> Record? {
        do {
            return try record()
        } catch StoreError.corruptRecord {
            return nil
        }
    }

    /// The path of the store in use. A restored store that is missing is an error, never a new store.
    func currentPath() throws -> String {
        let record = try self.record()
        let url = databaseURL(record.current)
        guard !Self.exists(recordURL) || Self.exists(url) else { throw StoreError.storage("the store's file is missing") }
        return url.path
    }

    /// The stores that can be put back, the newest first: those in the list, then any other that is here.
    /// With a damaged list that is every store, the one that was in use too.
    public func keptStores() throws -> [KeptStore] {
        let record = try recordIfWhole()
        let listed = (record?.kept ?? []).filter { kept -> Bool in Self.exists(databaseURL(kept.name)) }
        let known = Set(listed.map { kept -> String in kept.name } + (record.map { record -> [String] in [record.current] } ?? []))
        let others = try storeNames()
            .filter { name -> Bool in !known.contains(name) }
            .map { name -> KeptStore in KeptStore(name: name, replacedAtMs: lastChangeMs(name)) }
            .sorted { one, other -> Bool in one.replacedAtMs > other.replacedAtMs }
        return listed + others
    }

    private func lastChangeMs(_ name: String) -> Int64 {
        let dates = ["", "-wal"].compactMap { suffix -> Date? in
            let attributes = try? FileManager.default.attributesOfItem(atPath: databaseURL(name).path + suffix)
            return attributes?[.modificationDate] as? Date
        }
        return Int64((dates.max() ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970 * 1_000)
    }

    // MARK: Launch

    /// The path of the store to open. Called once, before any store is open: what a stopped backup or
    /// restore left goes, and a switch that is not known to be on permanent storage is put there. Throws
    /// when that fails, because whatever is then written could be in the store that is not in use later.
    public func pathAtLaunch() throws -> String {
        Self.switching.lock(waiting: calls.waits)
        defer { Self.switching.unlock() }
        removePlainCopies()
        removeUnusedStores()
        try settle()
        return try currentPath()
    }

    /// Removes every plain copy nobody works with. What cannot be removed now is tried again at the next
    /// call: before each backup and restore, when the phone is unlocked, and at launch.
    public func removePlainCopies() {
        PlainCopies.shared.sweep { active -> Void in
            // Not there, or it cannot be read now: then nobody knows what is in it.
            guard let names = try? calls.list(workURL) else { return }
            let places = names.map { name -> URL in workURL.appendingPathComponent(name, isDirectory: true) }
            for place in places where !active.contains(place.path) { try? calls.removeCopy(place) }
            // Only an empty folder goes this way.
            _ = rmdir(workURL.path)
        }
    }

    private func removeUnusedStores() {
        guard let record = try? self.record(), let places = try? storeFolders() else { return }
        let used = Set([record.current] + record.kept.map { kept -> String in kept.name })
        for place in places where Self.isUnused(place) && !used.contains(place.lastPathComponent) {
            Self.removeStore(at: place)
        }
    }

    /// The database first. A stop in between then leaves a folder that still counts as unused, never a
    /// store without its mark.
    private static func removeStore(at place: URL) {
        let database = place.appendingPathComponent(databaseName)
        try? FileManager.default.removeItem(at: database)
        guard !exists(database) else { return }
        try? FileManager.default.removeItem(at: place)
    }

    /// Whatever `current.json` says now is what it says from now on, also after a power failure.
    private func settle() throws {
        guard Self.exists(unsettledURL) else { return }
        _ = try self.record()
        try atStep(.settling)
        if Self.exists(recordURL) { try flush(recordURL) }
        try flushFolder(folder, with: unsettledURL)
        // If this comes back after a power failure, the same is done once more.
        try FileManager.default.removeItem(at: unsettledURL)
    }

    // MARK: Work

    /// A new folder for plain copies, used by one backup or one restore only.
    func makeWorkFolder(_ name: String) throws -> URL {
        let url = workURL.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try PlainCopies.shared.make(url) {
            try makeProtectedFolder(url)
            #if canImport(Darwin)
            var work = workURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try work.setResourceValues(values)
            #endif
        }
        return url
    }

    /// The work is over, whatever came of it. If the copy cannot be removed now, it is a leftover.
    func endWork(_ url: URL) {
        PlainCopies.shared.end(url)
        try? calls.removeCopy(url)
    }

    /// With the protection of the store itself: what is made in it gets the same.
    func makeProtectedFolder(_ url: URL) throws {
        #if os(iOS) || os(watchOS)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
    }

    // MARK: Putting a store in use

    /// Puts the checked, closed database at `candidate` in use from the next launch on. If this throws, the
    /// same store is in use as before, and what was made here is removed. With `overDamagedList` a new list
    /// takes the place of one that is damaged or gone; the damaged one is kept beside it, and so is every
    /// store. The caller holds `switching`.
    func putInUse(_ candidate: URL, epoch: UUID, overDamagedList: Bool, nowMs: Int64) throws -> RestoreResult {
        let files = FileManager.default
        let before: Record?
        if overDamagedList {
            guard try recordIfWhole() == nil else { throw StoreError.conflict("the list of stores is whole") }
            before = nil
            if Self.exists(recordURL) {
                let copy = folder.appendingPathComponent("current-damaged-\(UUID().uuidString).json")
                try files.copyItem(at: recordURL, to: copy)
                try flush(copy)
            }
        } else {
            try settle()
            before = try self.record()
        }
        let name = Self.prefix + epoch.uuidString
        let place = folder.appendingPathComponent(name, isDirectory: true)
        let draft = folder.appendingPathComponent("current.new")
        // What fails below removes this folder, so it must be a new one.
        guard !Self.exists(place) else { throw StoreError.conflict("the store is here already") }
        do {
            try makeProtectedFolder(place)
            try Data().write(to: Self.mark(place))
            try flushFolder(place, with: Self.mark(place))
            try atStep(.installFolderMade)
            try files.moveItem(at: candidate, to: databaseURL(name))
            try atStep(.installMoved)
            try flush(databaseURL(name))
            try flushFolder(place, with: databaseURL(name))
            try flushFolder(folder, with: databaseURL(name))
            try atStep(.installFlushed)
            // From here on there is a list, so that losing the rename below leaves the old one, not none.
            if let before, !Self.exists(recordURL), Self.exists(databaseURL(before.current)) {
                try write(before, to: draft)
                try replaceRecord(with: draft)
                try flushFolder(folder, with: recordURL)
            }
            var kept = before?.kept ?? []
            if let before, Self.exists(databaseURL(before.current)) {
                kept.insert(KeptStore(name: before.current, replacedAtMs: nowMs), at: 0)
            }
            try write(Record(current: name, kept: kept), to: draft)
            try atStep(.installListWritten)
            // Both durable before the switch: the store may be in use, and the switch is not settled.
            try files.removeItem(at: Self.mark(place))
            try flushFolder(place, with: databaseURL(name))
            try Data().write(to: unsettledURL)
            try flush(unsettledURL)
            try flushFolder(folder, with: unsettledURL)
            try atStep(.installReady)
            try replaceRecord(with: draft)
        } catch {
            try? files.removeItem(at: draft)
            Self.removeStore(at: place)
            try? files.removeItem(at: unsettledURL)
            throw error
        }
        // The switch was made, and nothing here undoes it. Only a flush that worked makes it certain.
        do {
            try atStep(.switchMade)
            try flushFolder(folder, with: recordURL)
        } catch {
            return .unknown
        }
        try? files.removeItem(at: unsettledURL)
        try? atStep(.switched)
        return .restored
    }

    private func write(_ record: Record, to draft: URL) throws {
        try BodyCoding.encode(record).write(to: draft)
        try flush(draft)
    }

    private func replaceRecord(with draft: URL) throws {
        try Self.check(rename(draft.path, recordURL.path) == 0 ? 0 : errno)
    }

    /// Puts a file on permanent storage, or throws. Nothing weaker counts.
    func flush(_ url: URL) throws { try Self.check(Self.ask(calls.fullFlush, url)) }

    /// The same for the names in a folder. Where the system has no full flush for a folder, the folder goes
    /// to the drive, and a full flush of `file`, on the same drive, puts both on permanent storage. Any other
    /// failure is one.
    func flushFolder(_ url: URL, with file: URL) throws {
        let failure = Self.ask(calls.fullFlush, url)
        guard Self.isUnsupported(failure) else { return try Self.check(failure) }
        try Self.check(Self.ask(calls.flush, url))
        try flush(file)
    }

    /// 0, or the system's error.
    static func ask(_ call: (Int32) -> Int32, _ url: URL) -> Int32 {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return errno }
        defer { _ = close(descriptor) }
        while call(descriptor) == -1 {
            let failure = errno
            if failure != EINTR { return failure }
        }
        return 0
    }

    private static func isUnsupported(_ failure: Int32) -> Bool {
        failure == ENOTSUP || failure == EOPNOTSUPP
    }

    private static func check(_ failure: Int32) throws {
        guard failure == 0 else { throw POSIXError(POSIXError.Code(rawValue: failure) ?? .EIO) }
    }
}
