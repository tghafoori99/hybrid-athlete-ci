import Foundation
import GRDB
import XCTest
import TrainingSession
import TrainingSync
@testable import TrainingStore

/// A flag a test can flip from outside a database closure.
final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(on: Bool) { value = on }
    var isOn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ on: Bool) {
        lock.lock()
        value = on
        lock.unlock()
    }
}

/// A temporary folder of databases for one test.
final class StoreFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func path(_ name: String) -> String {
        url.appendingPathComponent("\(name).sqlite").path
    }

    func open(_ name: String, _ role: DeviceRole) throws -> AppDatabase {
        try AppDatabase(path: path(name), role: role, nowMs: 1)
    }

    /// A store whose named command throws inside its transaction, before COMMIT, while `fault` is on.
    func failingBeforeCommit(_ name: String, _ role: DeviceRole, command: String, fault: Fault) throws -> AppDatabase {
        try AppDatabase(path: path(name), role: role, nowMs: 1) { _, operation in
            if operation == command, fault.isOn {
                throw StoreError.storage("injected failure")
            }
        }
    }

    /// A store whose named command's COMMIT itself fails while `fault` is on: a deferred foreign
    /// key is checked only at COMMIT, so the body succeeds and COMMIT is refused.
    func failingAtCommit(_ name: String, _ role: DeviceRole, command: String, fault: Fault) throws -> AppDatabase {
        try AppDatabase(path: path(name), role: role, nowMs: 1) { db, operation in
            guard operation == command, fault.isOn else { return }
            try db.execute(sql: """
                CREATE TABLE fault_parent (id INTEGER PRIMARY KEY);
                CREATE TABLE fault_child (
                    parent_id INTEGER REFERENCES fault_parent(id) DEFERRABLE INITIALLY DEFERRED);
                INSERT INTO fault_child (parent_id) VALUES (42);
                """)
        }
    }
}

/// Runs a command to completion the way the app does, on the calling thread.
@discardableResult
func runCommand(_ session: WatchSession, _ command: WatchCommand?, on store: AppDatabase, nowMs: Int64,
             file: StaticString = #filePath, line: UInt = #line) throws -> WatchFeedback {
    let command = try XCTUnwrap(command, "no command was offered", file: file, line: line)
    return session.complete(command, command.run(on: store, nowMs: nowMs), nowMs: nowMs)
}

/// Starts the synthetic workout through the start screen.
func startWorkout(_ session: WatchSession, _ store: AppDatabase, nowMs: Int64 = 500) throws {
    try runCommand(session, session.beginStart(), on: store, nowMs: nowMs)
    XCTAssertEqual(session.screen.phase, .logging)
}

extension WatchSession {
    /// A crown turn drawn on the entry on screen now (the editor if open), for its highlighted
    /// field: what the watch's view sends when nothing changed between drawing and turning.
    func setCrownValue(_ value: Double) {
        guard let key = screen.editor?.key ?? screen.current?.key,
              let field = screen.editor?.entry.focus ?? screen.current?.entry.focus
        else { return }
        setCrownValue(CrownTurn(value: value, field: field, entry: key, setUpValue: -1, ownsCrown: true))
    }
}

/// Sets the entry's reps with the crown and logs it.
@discardableResult
func logSet(_ session: WatchSession, _ store: AppDatabase, reps: Int64, nowMs: Int64) throws -> WatchFeedback {
    session.focus(.reps)
    session.setCrownValue(Double(reps))
    return try runCommand(session, session.beginLog(session.screen.current?.key), on: store, nowMs: nowMs)
}

/// The logged set at `index`, or a test failure (not a crash) when there is none, so a broken rule
/// is reported as a failed test.
func loggedSet(_ session: WatchSession, _ index: Int, file: StaticString = #filePath, line: UInt = #line) throws -> LoggedSetRow {
    let rows = session.screen.loggedSets
    guard rows.indices.contains(index) else {
        XCTFail("there is no logged set \(index + 1); the screen shows \(rows.count)", file: file, line: line)
        throw StoreError.invalid("no such logged set")
    }
    return rows[index]
}

/// Delivers every pending operation to the phone in sequence order and records the receipts.
func sync(_ watch: AppDatabase, _ phone: AppDatabase) throws {
    for entry in try watch.pendingOperations() {
        try watch.acknowledge(try phone.ingest(entry.operation, nowMs: 50), nowMs: 60)
    }
}

/// Stands in for the system's notification centre. Like the app's adapter, it reports the outcome
/// of every `schedule` through `report`, at once or, with `holdReports`, when the test says so;
/// `refuseAdds` makes the system refuse them.
final class FakeScheduler: RestAlertScheduler {
    private(set) var pending: [String: ScheduledRestAlert] = [:]
    private(set) var requests: [RestAlertRequest] = []
    private(set) var cancelCalls = 0
    var refuseAdds: String?
    var holdReports = false
    private var held: [(RestAlertRequest, String?)] = []
    var report: ((RestAlertRequest, String?) -> Void)?

    var scheduleCalls: Int { requests.count }

    func schedule(_ request: RestAlertRequest) {
        requests.append(request)
        let failure = refuseAdds
        if failure == nil {
            pending[request.alert.identifier] = request.alert
        }
        if holdReports {
            held.append((request, failure))
        } else {
            report?(request, failure)
        }
    }

    func cancel(identifiers: [String]) {
        cancelCalls += 1
        for identifier in identifiers { pending[identifier] = nil }
    }

    /// Delivers the held reports now, oldest first.
    func deliverHeldReports() {
        let batch = held
        held.removeAll()
        for (request, failure) in batch { report?(request, failure) }
    }

    var alerts: [ScheduledRestAlert] {
        pending.values.sorted { $0.identifier < $1.identifier }
    }

    /// Puts something in the queue directly, as an earlier run of the app might have left it.
    func preload(_ alert: ScheduledRestAlert) {
        pending[alert.identifier] = alert
    }
}

/// Delivers synchronously to the peer engine. Each switch models one thing a real link does.
final class FakeTransport: LinkTransport, @unchecked Sendable {
    var activated = true
    var reachable = true
    private(set) var queue: [Data] = []
    weak var peer: LinkEngine?

    var isActivated: Bool { activated }
    var isReachable: Bool { reachable }
    var queuedPayloads: [Data] { queue }

    func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
        guard let peer else {
            failure(StoreError.storage("no peer"))
            return
        }
        guard let reply else {
            peer.receive(payload)
            return
        }
        reply(peer.receiveExpectingReply(payload))
    }

    func enqueue(_ payload: Data) {
        queue.append(payload)
    }

    func deliverQueued() {
        let batch = queue
        queue.removeAll()
        for payload in batch { peer?.receive(payload) }
    }
}

/// Undo's two taps (D6): arms Undo with the key on screen and returns the "Undo set N" button's
/// key, or nil when Undo could not be armed.
/// The Finish screen's key: the one on show, or a new one presented from the Finish button.
func openedFinishKey(_ session: WatchSession) -> ShownKey? {
    if let open = session.screen.finishConfirmKey { return open }
    guard session.openFinish(session.screen.finishKey) else { return nil }
    return session.screen.finishConfirmKey
}

func armedUndoKey(_ session: WatchSession) -> ShownKey? {
    guard session.armUndo(session.screen.undoKey, nowMs: 0) else { return nil }
    return session.screen.undoConfirmKey
}
