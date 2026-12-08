import Foundation
import GRDB
@testable import TrainingStore
@testable import TrainingSync

/// The link from one engine to the other, at once. A test can stand between a question and its answer.
final class ReturnWire: LinkTransport, @unchecked Sendable {
    var isActivated = true
    /// Runs once, the next time the engine looks whether the peer is in reach.
    var onNextLook: (() -> Void)?
    private var inReach = true
    var isReachable: Bool {
        get {
            let look = onNextLook
            onNextLook = nil
            look?()
            return inReach
        }
        set { inReach = newValue }
    }
    var failSends = false
    weak var peer: LinkEngine?
    private(set) var queuedPayloads: [Data] = []
    private(set) var questions: [Data] = []
    /// The number of the question, from 1, its answer, and what gives an answer to the watch.
    var onAnswer: (Int, Data?, @escaping @Sendable (Data?) -> Void) -> Void = { _, answer, reply in reply(answer) }

    func send(_ payload: Data, reply: (@Sendable (Data?) -> Void)?, failure: @escaping @Sendable (any Error) -> Void) {
        var isQuestion = false
        if case .returnQuestion? = try? LinkWire.decode(payload) {
            isQuestion = true
            questions.append(payload)
        }
        guard !failSends, let peer else {
            failure(StoreError.storage("not delivered"))
            return
        }
        guard let reply else {
            peer.receive(payload)
            return
        }
        let answer = peer.receiveExpectingReply(payload)
        if isQuestion {
            onAnswer(questions.count, answer, reply)
        } else {
            reply(answer)
        }
    }

    func enqueue(_ payload: Data) { queuedPayloads.append(payload) }
}

final class ReturnEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [LinkEvent] = []

    func add(_ event: LinkEvent) {
        lock.lock()
        list.append(event)
        lock.unlock()
    }

    var all: [LinkEvent] {
        lock.lock()
        defer { lock.unlock() }
        return list
    }

    /// How many came back, per return.
    var returned: [Int] {
        all.compactMap { event -> Int? in
            guard case .setsReturned(let count, _) = event else { return nil }
            return count
        }
    }

    var refusals: Int {
        all.filter { event -> Bool in
            if case .refused = event { return true }
            return false
        }.count
    }
}

/// Both engines, in reach of each other.
struct ReturnLink {
    let watch: LinkEngine
    let phone: LinkEngine
    let toPhone = ReturnWire()
    let toWatch = ReturnWire()
    let watchEvents = ReturnEvents()
    let phoneEvents = ReturnEvents()

    init(_ watch: AppDatabase, _ phone: AppDatabase) {
        let ofWatch = watchEvents
        let ofPhone = phoneEvents
        self.watch = LinkEngine(
            store: watch, transport: toPhone, nowMs: { 900_000 }, monotonicMs: { 0 },
            onEvent: { event in ofWatch.add(event) })
        self.phone = LinkEngine(
            store: phone, transport: toWatch, nowMs: { 800_000 }, monotonicMs: { 0 },
            onEvent: { event in ofPhone.add(event) })
        toPhone.peer = self.phone
        toWatch.peer = self.watch
    }

    /// The watch's session becomes active, with the phone there until it is done. Returns how many came back.
    @discardableResult
    func activateWatch() -> [Int] {
        withExtendedLifetime(phone) { watch.activated() }
        return watchEvents.returned
    }
}

/// A watch and its phone with one open workout: a warm-up and 3 sets, 3 sets, 3 sets. The phone has its start.
struct ReturnPair {
    let watch: AppDatabase
    let phone: AppDatabase
    let workoutID: UUID
    let exercises: [StartedExercise]

    init(_ dir: PlanFolder, _ name: String = "one") throws {
        watch = try dir.open("watch \(name)", .watch)
        phone = try dir.open("phone \(name)", .phone)
        try watch.recordPhoneSupport(try phone.phoneSupport(), nowMs: 5)
        let started = try WatchWorkout.start(watch, plan: .gymA).started
        workoutID = started.workoutID
        exercises = started.exercises
        try syncOperations(watch, phone)
    }

    var slots: [UUID] {
        exercises.flatMap { exercise -> [UUID] in exercise.slots.map { slot -> UUID in slot.occurrenceID } }
    }

    /// The watch as it was before `commands`, all of which reached the phone. Nothing here cuts power to a
    /// device: a lost commit is a copy of the store from before it.
    func lose(_ dir: PlanFolder, _ name: String, _ commands: (AppDatabase) throws -> Void) throws -> AppDatabase {
        let older = try copyStore(watch, dir, name)
        try commands(watch)
        try syncOperations(watch, phone)
        return older
    }

    /// Logs the slots in `range`, in order.
    func log(_ range: Range<Int>, on store: AppDatabase) throws {
        for index in range {
            let nowMs = Int64(10_000 + index * 1_000)
            _ = try store.confirmSet(
                token: UUID(), occurrenceID: slots[index], values: lift(Int64(index + 1)), nowMs: nowMs)
        }
    }

    /// `count` extra sets: two operations each, in one commit.
    func logExtra(_ count: Int, on store: AppDatabase) throws {
        for index in 0..<count {
            let nowMs = Int64(50_000 + index * 1_000)
            _ = try store.addAndConfirmSet(
                addToken: UUID(), confirmToken: UUID(), performedExerciseID: exercises[1].performedExerciseID,
                kind: .working, values: lift(Int64(index % 20 + 1)), nowMs: nowMs)
        }
    }
}

func copyStore(_ store: AppDatabase, _ dir: PlanFolder, _ name: String, _ role: DeviceRole = .watch) throws -> AppDatabase {
    try AppDatabase.copy(store.dbQueue, to: URL(fileURLWithPath: dir.path(name)))
    return try dir.open(name, role)
}

/// Everything that was trained and written down for the phone. Not the rest that runs, nor when a row was made.
func returnHistory(_ store: AppDatabase) throws -> [[DumpRow]] {
    let queries = [
        """
        SELECT id, planned_session_id, status, started_at_ms, finished_at_ms, writer_installation_id, writer_epoch,
               writer_generation, revision FROM workout ORDER BY id
        """,
        "SELECT * FROM performed_exercise ORDER BY id",
        "SELECT * FROM set_occurrence ORDER BY id",
        "SELECT * FROM set_occurrence_added ORDER BY occurrence_id",
        "SELECT * FROM set_attempt ORDER BY id",
        "SELECT * FROM workout_change ORDER BY workout_id, number",
        "SELECT * FROM swapped_exercise ORDER BY performed_exercise_id",
        "SELECT * FROM confirm_rest ORDER BY operation_id",
        """
        SELECT operation_id, sequence, kind, workout_id, wire, status, receiver_installation_id, receiver_epoch,
               receipt_reason FROM operation_outbox ORDER BY sequence
        """,
    ]
    return try store.dbQueue.read { db -> [[DumpRow]] in
        try queries.map { sql -> [DumpRow] in try DumpRow.fetchAll(db, sql) }
    }
}
