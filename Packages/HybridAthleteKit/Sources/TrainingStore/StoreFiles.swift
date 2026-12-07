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
//   store-<UUID>/            a restored store, also called hybrid.sqlite
//   current.json             which of them is in use, and which were; absent until the first restore
//   work/                    plain copies while a backup or restore runs
//
// A restore writes the new store beside the old one and then replaces `current.json` with one rename.
// A stop at any moment leaves either the old store in use or the new one, each whole. No store that was
// ever in use is deleted here.

/// A store a restore replaced. It stays on the phone and can be put back.
public struct KeptStore: Codable, Equatable, Sendable, Identifiable {
    let name: String
    public let replacedAtMs: Int64

    public var id: String { name }
}

/// The moments at which tests make a backup or a restore fail, or look at the files as a sudden stop
/// would leave them.
enum BackupStep: String, CaseIterable, Sendable {
    // Backup.
    case backupCopied, backupCleaned, backupCopiedClean, backupSealed
    // Restore, until the owner confirms.
    case restoreOpened, restoreWritten, restoreChecked, restoreUpgraded, restoreTried
    // Restore, after that. `switched` comes after the last moment that can fail.
    case installFolderMade, installMoved, installFlushed, installListWritten, switched

    static let backup: [BackupStep] = [.backupCopied, .backupCleaned, .backupCopiedClean, .backupSealed]
    static let prepare: [BackupStep] = [.restoreOpened, .restoreWritten, .restoreChecked, .restoreUpgraded, .restoreTried]
    static let install: [BackupStep] = [.installFolderMade, .installMoved, .installFlushed, .installListWritten]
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
    /// Test seam; the apps never set it.
    let atStep: @Sendable (BackupStep) throws -> Void

    /// `folder` must exist and have the store's file protection.
    public init(folder: URL) {
        self.init(folder: folder, atStep: { _ in })
    }

    init(folder: URL, atStep: @escaping @Sendable (BackupStep) throws -> Void) {
        self.folder = folder
        self.atStep = atStep
    }

    var recordURL: URL { folder.appendingPathComponent("current.json") }
    var workURL: URL { folder.appendingPathComponent("work", isDirectory: true) }

    func databaseURL(_ name: String) -> URL {
        let place = name == Self.originalName ? folder : folder.appendingPathComponent(name, isDirectory: true)
        return place.appendingPathComponent(Self.databaseName)
    }

    private static func isValid(_ name: String) -> Bool {
        name == originalName || (name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil)
    }

    /// The folders of restored stores, in use or not.
    private func storeFolders() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { name -> Bool in name != Self.originalName && Self.isValid(name) }
            .map { name -> URL in folder.appendingPathComponent(name, isDirectory: true) }
    }

    /// In a restored store's folder until the store is in use.
    private static func mark(_ place: URL) -> URL { place.appendingPathComponent("not-in-use") }

    /// Never in use: marked, or a stop came before the mark and so before the database.
    private static func isUnused(_ place: URL) -> Bool {
        FileManager.default.fileExists(atPath: mark(place).path)
            || !FileManager.default.fileExists(atPath: place.appendingPathComponent(databaseName).path)
    }

    /// Throws when `current.json` cannot be read, or is gone while a restored store is here: guessing
    /// could open a store that was replaced, or make an empty one.
    func record() throws -> Record {
        guard FileManager.default.fileExists(atPath: recordURL.path) else {
            if FileManager.default.fileExists(atPath: folder.path) {
                guard try storeFolders().allSatisfy({ place -> Bool in Self.isUnused(place) }) else {
                    throw StoreError.corruptRecord("current.json")
                }
            }
            return Record(current: Self.originalName, kept: [])
        }
        let record = try JSONDecoder().decode(Record.self, from: try Data(contentsOf: recordURL))
        guard record.format == 1, Self.isValid(record.current),
              record.kept.allSatisfy({ kept -> Bool in Self.isValid(kept.name) })
        else { throw StoreError.corruptRecord("current.json") }
        return record
    }

    /// The path of the store in use. A restored store that is missing is an error, never a new store.
    public func currentPath() throws -> String {
        let record = try self.record()
        let path = databaseURL(record.current).path
        guard !FileManager.default.fileExists(atPath: recordURL.path) || FileManager.default.fileExists(atPath: path) else {
            throw StoreError.storage("the store's file is missing")
        }
        return path
    }

    /// The stores earlier restores replaced, the newest first.
    public func keptStores() throws -> [KeptStore] { try record().kept }

    /// At launch, before the store opens: removes plain copies that a stopped backup or restore left,
    /// and a restored store that was never put in use.
    public func removeLeftovers() {
        let files = FileManager.default
        try? files.removeItem(at: workURL)
        guard let record = try? self.record(), let places = try? storeFolders() else { return }
        let used = Set([record.current] + record.kept.map { kept -> String in kept.name })
        for place in places where Self.isUnused(place) {
            // In use and still marked: the stop came right after the switch.
            try? files.removeItem(at: used.contains(place.lastPathComponent) ? Self.mark(place) : place)
        }
    }

    // MARK: Work

    /// A new, empty folder for plain copies.
    func makeWorkFolder(_ name: String) throws -> URL {
        let url = workURL.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        try makeProtectedFolder(url)
        #if canImport(Darwin)
        var work = workURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try work.setResourceValues(values)
        #endif
        return url
    }

    /// With the protection of the store itself: what is made in it gets the same.
    private func makeProtectedFolder(_ url: URL) throws {
        #if os(iOS) || os(watchOS)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
    }

    // MARK: Putting a store in use

    /// Puts the checked, closed database at `candidate` in use from the next launch on. Until the rename
    /// of `current.json` succeeds, everything is as it was, and what was made here is removed.
    func putInUse(_ candidate: URL, nowMs: Int64) throws {
        let files = FileManager.default
        let before = try self.record()
        let name = Self.prefix + UUID().uuidString
        let place = folder.appendingPathComponent(name, isDirectory: true)
        let draft = folder.appendingPathComponent("current.new")
        do {
            try makeProtectedFolder(place)
            try Data().write(to: Self.mark(place))
            try Self.flush(place)
            try atStep(.installFolderMade)
            try files.moveItem(at: candidate, to: databaseURL(name))
            try atStep(.installMoved)
            try Self.flush(databaseURL(name))
            try Self.flush(place)
            try Self.flush(folder)
            try atStep(.installFlushed)
            var kept = before.kept
            if files.fileExists(atPath: databaseURL(before.current).path) {
                kept.insert(KeptStore(name: before.current, replacedAtMs: nowMs), at: 0)
            }
            try BodyCoding.encode(Record(current: name, kept: kept)).write(to: draft)
            try Self.flush(draft)
            try atStep(.installListWritten)
            guard rename(draft.path, recordURL.path) == 0 else { throw Self.systemError() }
        } catch {
            try? files.removeItem(at: draft)
            try? files.removeItem(at: place)
            throw error
        }
        // The switch has happened, and nothing undoes it. The mark goes only once the switch is on
        // permanent storage; otherwise the next launch removes it.
        let isFlushed = (try? Self.flush(folder)) != nil
        try? atStep(.switched)
        if isFlushed { try? files.removeItem(at: Self.mark(place)) }
    }

    /// Asks the system to put a file or a folder on permanent storage.
    private static func flush(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw systemError() }
        defer { _ = close(descriptor) }
        // Not every file system takes the full flush for a folder; the plain one is then the most there is.
        guard WALFlusher.systemSync(descriptor) != -1 || fsync(descriptor) != -1 else { throw systemError() }
    }

    private static func systemError() -> POSIXError { POSIXError(POSIXError.Code(rawValue: errno) ?? .EIO) }
}
