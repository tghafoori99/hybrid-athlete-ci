import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// F3-07c (R4): the flushes asked for since this store opened. Shown in Diagnostics.
public struct StoreFlushStatus: Equatable, Sendable {
    /// How long the last one took, whether or not it succeeded.
    public internal(set) var lastMs: Double?
    public internal(set) var failures = 0

    /// "8.4 ms · 0 failed"
    public var line: String {
        guard let lastMs else { return "none" }
        return String(format: "%.1f ms", lastMs) + " · \(failures) failed"
    }
}

/// Asks the system to put what was committed on permanent storage. False if it could not.
/// A protocol, so host tests can see when it is called and make it fail.
protocol StoreFlusher: Sendable {
    func flush() -> Bool
}

/// F3-07c (R4): a full flush through the write-ahead log, where a commit is written.
///
/// Why the `-wal` file: SQLite's POSIX locks are on the database file and the `-shm` file, and
/// closing any descriptor of a locked file drops all of the process's locks on it
/// (sqlite.org/howtocorrupt.html, 2.2; sqlite.org/walformat.html, 2.3). No lock is on the `-wal`
/// file. SQLite deletes that file only when the last connection closes (sqlite.org/wal.html), so
/// the descriptor, opened once and kept, names the same file for as long as the store is open.
///
/// `F_FULLFSYNC` also covers a checkpoint: it asks the drive to flush everything it has buffered,
/// not only this file (Apple's fcntl manual page).
final class WALFlusher: StoreFlusher, @unchecked Sendable {
    private let path: String
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private let sync: @Sendable (Int32) -> Int32

    /// `sync` is a test seam at the system call; the apps use `systemSync`.
    init(databasePath: String, sync: @escaping @Sendable (Int32) -> Int32 = { WALFlusher.systemSync($0) }) {
        path = databasePath + "-wal"
        self.sync = sync
    }

    /// The system's full flush of `descriptor`: -1, with `errno` set, if it failed.
    static func systemSync(_ descriptor: Int32) -> Int32 {
        #if canImport(Darwin)
        return fcntl(descriptor, F_FULLFSYNC)
        #else
        return fsync(descriptor)
        #endif
    }

    deinit {
        if descriptor >= 0 { _ = close(descriptor) }
    }

    func flush() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if descriptor < 0 {
            // Never creates the file. If it cannot be opened now, the next flush tries again.
            descriptor = open(path, O_RDONLY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { return false }
        var result: Int32
        repeat {
            result = sync(descriptor)
        } while result == -1 && errno == EINTR
        return result != -1
    }
}

/// Runs and times the flushes. A failure is counted and nothing else: the commit stands.
final class StoreFlushes: @unchecked Sendable {
    private let flusher: any StoreFlusher
    private let lock = NSLock()
    private var current = StoreFlushStatus()

    init(_ flusher: any StoreFlusher) {
        self.flusher = flusher
    }

    /// Never waits for a flush that is running, so Diagnostics can be read at any time.
    var status: StoreFlushStatus {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func run() {
        let began = DispatchTime.now().uptimeNanoseconds
        let flushed = flusher.flush()
        let elapsed = DispatchTime.now().uptimeNanoseconds - began
        lock.lock()
        defer { lock.unlock() }
        current.lastMs = Double(elapsed) / 1_000_000
        if !flushed { current.failures += 1 }
    }
}
