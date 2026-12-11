import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// F5-04a: one small file in a folder of its own, outside the store. Its content is replaced as a whole: after a stop at
/// any moment it is the old one or the new one. The folder is left out of the phone's own backups, so what is in it stays
/// with this phone.
public struct DurableFile: Sendable {
    let url: URL
    /// Only for its flushes. There is no store in this folder.
    private let files: StoreFiles
    private let calls: FileCalls

    private var folder: URL { url.deletingLastPathComponent() }

    public init(_ url: URL) {
        self.init(url, calls: FileCalls())
    }

    /// `calls` is a test seam.
    init(_ url: URL, calls: FileCalls) {
        self.url = url
        self.calls = calls
        files = StoreFiles(folder: url.deletingLastPathComponent(), calls: calls, atStep: { _ -> Void in })
    }

    /// Nil only when the system says that there is none. Whatever else is in the way, it throws.
    public func read() throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch {
            guard StoreFiles.ask({ _ -> Int32 in 0 }, url) == ENOENT else { throw error }
            return nil
        }
    }

    /// F5-04c: another file in the same folder, on the same drive.
    public func beside(_ name: String) -> DurableFile {
        DurableFile(folder.appendingPathComponent(name), calls: calls)
    }

    /// F5-04c: a replacement began and did not end, so which content is on permanent storage is in doubt.
    public var hasDraft: Bool { FileManager.default.fileExists(atPath: url.appendingPathExtension("new").path) }

    /// F5-04c: the names in the folder go to the drive, with this file if the system needs one.
    public func flushFolder() throws {
        try files.flushFolder(folder, with: self.url)
    }

    /// F5-04c: gone once this returns, also from permanent storage: the name is removed, then the folder goes to the
    /// drive with `other`, a file beside it. A name that cannot be removed gets `instead` as its content. If this
    /// throws, the file can still be there, gone, or with `instead`, or a draft of that is beside it. Trying again
    /// does all of it again, also when the name is already gone.
    public func remove(orReplaceWith instead: Data, flushingWith other: DurableFile) throws {
        let failure = calls.removeFile(url)
        guard failure == 0 || failure == ENOENT else { return try replace(with: instead) }
        try files.flushFolder(folder, with: other.url)
    }

    /// The new content is on permanent storage once this returns. If it throws, either one can be there.
    public func replace(with data: Data) throws {
        try files.makeProtectedFolder(folder)
        #if canImport(Darwin)
        var place = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try place.setResourceValues(values)
        #endif
        let draft = url.appendingPathExtension("new")
        try calls.writeFile(data, draft)
        try files.flush(draft)
        guard rename(draft.path, url.path) == 0 else { throw POSIXError(POSIXError.Code(rawValue: errno) ?? .EIO) }
        try files.flushFolder(folder, with: url)
        // The folder itself can be new.
        try files.flushFolder(folder.deletingLastPathComponent(), with: url)
    }
}
