import Foundation
import GRDB

/// What is asked of a connection, whether it is the store in use or a copy.
protocol StoreAccess {
    func read<T>(_ value: (Database) throws -> T) throws -> T
    func writeWithoutTransaction<T>(_ updates: (Database) throws -> T) throws -> T
}

extension DatabaseQueue: StoreAccess {}

/// The store's one connection, and the only way to it. After `close` every access throws `closed`.
///
/// F3-05: the app goes on with a store that a restore closed, until the owner opens it again. GRDB 7.12.1 does not
/// allow that: `DatabaseQueue.read` after `DatabaseQueue.close` passes SQLite a connection that is gone, and the
/// process ends. So this never calls that `close`. Two things hold instead:
///
/// - Every access looks at `isClosed` in GRDB's serial queue, where `close` sets it. So each one is either over before
///   `close` returns, or finds it set and does nothing, however early it began to wait.
/// - `close` lets the `DatabaseQueue` go, and GRDB closes the connection once nobody has it any more. So no access,
///   also a late one, meets a connection that is gone.
final class StoreQueue: StoreAccess, @unchecked Sendable {
    static let closed = StoreError.storage("the store is closed")

    let path: String
    private let lock = NSLock()
    /// Guarded by `lock`. Nil once closed.
    private var queue: DatabaseQueue?
    /// Read and written only inside an access of the connection.
    private var isClosed = false
    /// Test seam: an access has the connection and did not begin yet. The apps never set it.
    private let taken: @Sendable () -> Void

    init(_ queue: DatabaseQueue, taken: @escaping @Sendable () -> Void = {}) {
        path = queue.path
        self.queue = queue
        self.taken = taken
    }

    private func take() throws -> DatabaseQueue {
        lock.lock()
        let queue = self.queue
        lock.unlock()
        guard let queue else { throw Self.closed }
        taken()
        return queue
    }

    private func ifOpen<T>(_ db: Database, _ body: (Database) throws -> T) throws -> T {
        guard !isClosed else { throw Self.closed }
        return try body(db)
    }

    func read<T>(_ value: (Database) throws -> T) throws -> T {
        try take().read { db -> T in try ifOpen(db, value) }
    }

    func write<T>(_ updates: (Database) throws -> T) throws -> T {
        try take().write { db -> T in try ifOpen(db, updates) }
    }

    func writeWithoutTransaction<T>(_ updates: (Database) throws -> T) throws -> T {
        try take().writeWithoutTransaction { db -> T in try ifOpen(db, updates) }
    }

    /// Waits for the accesses before it. Cannot fail, and a second time does nothing. Not from inside an access.
    func close() {
        lock.lock()
        let last = queue
        queue = nil
        lock.unlock()
        last?.writeWithoutTransaction { _ -> Void in isClosed = true }
    }
}
