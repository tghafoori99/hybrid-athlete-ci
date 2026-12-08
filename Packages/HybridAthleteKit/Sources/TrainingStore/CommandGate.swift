import Foundation

/// F3-08: keeps a tap on the watch and a return from the phone apart.
///
/// A command that the screen accepted has the gate from the tap until its result, and a return that comes
/// meanwhile is dropped. While a return is written the screen gets no command, nor after it until the screen has
/// read the store again: what a button showed may no longer be so. Nothing here waits, and the lock is never held
/// while something is written.
public final class CommandGate: @unchecked Sendable {
    private let lock = NSLock()
    private var commands = 0
    private var isReturning = false
    private var returns = 0

    /// How many returns were stored since the store was opened. Read it before the store.
    public var returnCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return returns
    }

    /// A tap. `read` is the `returnCount` the screen was drawn from. True: `endCommand` must follow.
    public func beginCommand(read: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isReturning, read == returns else { return false }
        commands += 1
        return true
    }

    /// The command has its result, whatever it is.
    public func endCommand() {
        lock.lock()
        commands -= 1
        lock.unlock()
    }

    /// Runs `write`, which says how many operations it stored. 0, and it does not run, while a command has the gate.
    func writeReturn(_ write: () throws -> Int) rethrows -> Int {
        guard beginReturn() else { return 0 }
        var stored = 0
        defer { endReturn(stored: stored) }
        stored = try write()
        return stored
    }

    private func beginReturn() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard commands == 0, !isReturning else { return false }
        isReturning = true
        return true
    }

    private func endReturn(stored: Int) {
        lock.lock()
        isReturning = false
        if stored > 0 { returns += 1 }
        lock.unlock()
    }
}
