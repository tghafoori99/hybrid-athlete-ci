import Foundation
import GRDB
import XCTest
@testable import TrainingStore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// NOT secure, and only in the tests: it has the shape of the real cipher (a key check, a keystream and a
/// tag over everything), so the file format and the restore can be tested where CryptoKit does not exist.
struct ToyCipher: BackupCipher {
    private static func digest(_ parts: [Data]) -> UInt64 {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325
        for part in parts {
            for byte in [UInt8](part) { value = (value ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
            value = (value ^ UInt64(part.count)) &* 0x0000_0100_0000_01B3
        }
        return value
    }

    private static func bytes(_ count: Int, seed: UInt64) -> [UInt8] {
        var generator = SplitMix64(state: seed)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count + 8)
        while bytes.count < count {
            let word = generator.next()
            for shift in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8(truncatingIfNeeded: word >> UInt64(shift))) }
        }
        return Array(bytes.prefix(count))
    }

    func randomBytes(_ count: Int) throws -> Data {
        Data((0..<count).map { _ -> UInt8 in UInt8.random(in: 0...255) })
    }

    func hash(_ data: Data) -> Data { Data(Self.bytes(32, seed: Self.digest([data]))) }

    func keyCheck(secret: Data, salt: Data) -> Data {
        Data(Self.bytes(16, seed: Self.digest([Data("check".utf8), secret, salt])))
    }

    func seal(_ plain: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data {
        let stream = Self.bytes(plain.count, seed: Self.digest([Data("seal".utf8), secret, salt]))
        let sealed = zip([UInt8](plain), stream).map { byte, key -> UInt8 in byte ^ key }
        return Data(sealed) + Data(Self.bytes(16, seed: Self.digest([secret, salt, header, plain])))
    }

    func open(_ sealed: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data {
        guard sealed.count >= 16 else { throw StoreError.invalid("too short") }
        let body = [UInt8](sealed.prefix(sealed.count - 16))
        let stream = Self.bytes(body.count, seed: Self.digest([Data("seal".utf8), secret, salt]))
        let plain = Data(zip(body, stream).map { byte, key -> UInt8 in byte ^ key })
        guard Data(sealed.suffix(16)) == Data(Self.bytes(16, seed: Self.digest([secret, salt, header, plain]))) else {
            throw StoreError.invalid("not authentic")
        }
        return plain
    }
}

/// Does something at a chosen step of a backup or a restore.
final class StepHook: @unchecked Sendable {
    private let lock = NSLock()
    private var action: ((BackupStep) throws -> Void)?
    private var seen: [BackupStep] = []

    func set(_ action: ((BackupStep) throws -> Void)?) {
        lock.lock()
        self.action = action
        lock.unlock()
    }

    func run(_ step: BackupStep) throws {
        lock.lock()
        seen.append(step)
        let action = self.action
        lock.unlock()
        try action?(step)
    }

    var steps: [BackupStep] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}

/// The system's flushes and removals, written down, and failing where a test says so.
final class SystemCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var answer: ((String, Int) -> Int32)?
    private var keepsCopies = false
    private var hidesCopies = false
    private var waits: (() -> Void)?

    /// From now on `answer` gets each flush (`full folder`, `full file`, `plain folder`) with its number, from
    /// 0 on, and gives the system's error, or 0 for the real call.
    func set(_ answer: ((String, Int) -> Int32)?) {
        lock.lock()
        self.answer = answer
        log = []
        lock.unlock()
    }

    func keepCopies(_ keeps: Bool) {
        lock.lock()
        keepsCopies = keeps
        lock.unlock()
    }

    /// The folder with the copies cannot be listed.
    func hideCopies(_ hides: Bool) {
        lock.lock()
        hidesCopies = hides
        lock.unlock()
    }

    /// `body` runs when a switch finds another one being made, before it waits.
    func onWait(_ body: @escaping () -> Void) {
        lock.lock()
        waits = body
        lock.unlock()
    }

    private func noteWait() {
        lock.lock()
        let waits = self.waits
        lock.unlock()
        waits?()
    }

    private func list(_ url: URL, _ real: (URL) throws -> [String]) throws -> [String] {
        lock.lock()
        let hides = hidesCopies
        lock.unlock()
        if hides { throw Injected() }
        return try real(url)
    }

    var flushes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    private func flush(_ kind: String, _ descriptor: Int32, _ real: (Int32) -> Int32) -> Int32 {
        var info = stat()
        let isFolder = fstat(descriptor, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
        let name = kind + (isFolder ? " folder" : " file")
        lock.lock()
        let failure = answer?(name, log.count) ?? 0
        log.append(name)
        lock.unlock()
        guard failure != 0 else { return real(descriptor) }
        errno = failure
        return -1
    }

    private func remove(_ url: URL) throws {
        lock.lock()
        let keeps = keepsCopies
        lock.unlock()
        if keeps { throw Injected() }
        try FileManager.default.removeItem(at: url)
    }

    var calls: FileCalls {
        let real = FileCalls()
        var calls = FileCalls()
        calls.fullFlush = { descriptor in self.flush("full", descriptor, real.fullFlush) }
        calls.flush = { descriptor in self.flush("plain", descriptor, real.flush) }
        calls.removeCopy = { url in try self.remove(url) }
        calls.list = { url in try self.list(url, real.list) }
        calls.waits = { self.noteWait() }
        return calls
    }
}

/// Counts what the cipher is asked for. With `extra` a sealed file is that much larger than it should be.
final class CountingCipher: BackupCipher, @unchecked Sendable {
    private let toy = ToyCipher()
    private let lock = NSLock()
    private let extra: Int
    private var asked: [String] = []

    init(extra: Int = 0) { self.extra = extra }

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    private func note(_ name: String) {
        lock.lock()
        asked.append(name)
        lock.unlock()
    }

    func randomBytes(_ count: Int) throws -> Data { try toy.randomBytes(count) }
    func hash(_ data: Data) -> Data {
        note("hash")
        return toy.hash(data)
    }
    func keyCheck(secret: Data, salt: Data) -> Data { toy.keyCheck(secret: secret, salt: salt) }
    func seal(_ plain: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data {
        note("seal")
        return try toy.seal(plain, secret: secret, salt: salt, authenticating: header) + Data(count: extra)
    }
    func open(_ sealed: Data, secret: Data, salt: Data, authenticating header: Data) throws -> Data {
        try toy.open(Data(sealed.prefix(sealed.count - extra)), secret: secret, salt: salt, authenticating: header)
    }
}

/// A phone's store folder, opened as the app does at launch.
final class BackupPhone {
    let folder: URL
    let hook = StepHook()
    let system = SystemCalls()
    let cipher = ToyCipher()
    let code: RecoveryCode
    let files: StoreFiles
    var store: AppDatabase

    init(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
        code = try RecoveryCode.make(with: cipher)
        let hook = self.hook
        files = StoreFiles(folder: folder, calls: system.calls, atStep: { step in try hook.run(step) })
        store = try Self.launch(files)
    }

    static func launch(_ files: StoreFiles) throws -> AppDatabase {
        try AppDatabase(path: try files.pathAtLaunch(), role: .phone, nowMs: 1)
    }

    func relaunch() throws { store = try Self.launch(files) }

    func backup(nowMs: Int64 = 5_000) throws -> Data {
        try files.makeBackup(of: store, code: code, cipher: cipher, app: "1.0 (1)", nowMs: nowMs).data
    }

    func prepare(_ file: Data) throws -> PreparedRestore {
        try files.prepareRestore(file, code: code, cipher: cipher, replacing: store)
    }

    /// The whole restore, and the app opened again.
    func restore(_ file: Data, nowMs: Int64 = 6_000) throws {
        try files.install(try prepare(file), closing: store, nowMs: nowMs)
        try relaunch()
    }

    /// The same on another phone: a file of `phone`, with its code.
    func restore(_ file: Data, of phone: BackupPhone) throws {
        let prepared = try files.prepareRestore(file, code: phone.code, cipher: cipher, replacing: store)
        try files.install(prepared, closing: store, nowMs: 6_000)
        try relaunch()
    }

    /// Every file under the folder, as paths relative to it.
    var paths: [String] {
        (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []).sorted()
    }
}

/// A failure made by a test.
struct Injected: Error {}

/// Values that only Health or the watch's sensors could have given, easy to find in a file.
enum HealthMarks {
    static let source = "ZQHEALTHSOURCE"
    static let removedSource = "ZQREMOVEDSOURCE"
    static let bundle = "zq.health.bundle"
    /// Long enough to have pages of its own, which are free pages once it is removed.
    static let anchor = Data(String(repeating: "ZQHEALTHANCHOR", count: 1_000).utf8)
    static let heartRate = 143.21875
    static let energy = 377.40625
    static let figures = SessionFigures(durationSeconds: 3_217, averageHeartRate: heartRate, activeKilocalories: energy)

    static func bigEndian(_ value: Double) -> Data {
        let bits = value.bitPattern
        return Data(stride(from: 56, through: 0, by: -8).map { shift -> UInt8 in UInt8(truncatingIfNeeded: bits >> UInt64(shift)) })
    }

    static let all: [(name: String, bytes: Data)] = [
        ("source", Data(source.utf8)), ("removed source", Data(removedSource.utf8)), ("bundle", Data(bundle.utf8)),
        ("anchor", Data("ZQHEALTHANCHOR".utf8)), ("heart rate", bigEndian(heartRate)), ("heart rate as text", Data("143.21875".utf8)),
        ("energy", bigEndian(energy)), ("energy as text", Data("377.40625".utf8)),
    ]
}

/// What `fillPhone` made.
struct PhoneHistory {
    let finishedID: UUID
    let openID: UUID
    let runs: [UUID]
    let pair: RunPair
    let bjjID: UUID
}

/// One of everything a phone can hold: a plan with two versions, a finished workout with a corrected, a
/// removed and an extra set and its figures, an open workout, runs with an answer and an effort, a run
/// Health removed, and an edited and a deleted BJJ session.
func fillPhone(_ phone: AppDatabase, _ watch: AppDatabase) throws -> PhoneHistory {
    for exercise in [PlanSample.press, PlanSample.squat] { try phone.saveExercise(exercise, nowMs: 10) }
    let workout = WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press)])
    try phone.saveWorkout(workout, nowMs: 11)
    try deliverPlan(phone, watch)
    try watch.recordPhoneSupport(PhoneSupport(senderInstallationID: phone.identity.installationID), nowMs: 12)

    let done = try startNext(watch, nowMs: 1_000)
    let slots = done.exercises[0].slots.map { slot -> UUID in slot.occurrenceID }
    let first = try watch.confirmSet(token: UUID(), occurrenceID: slots[0], values: lift(10), nowMs: 2_000)
    _ = try watch.correctSet(
        token: UUID(), attemptID: first.attemptID, expectedRevision: first.revision, values: lift(9), nowMs: 2_100)
    let second = try watch.confirmSet(token: UUID(), occurrenceID: slots[1], values: lift(8), nowMs: 3_000)
    _ = try watch.voidSet(token: UUID(), attemptID: second.attemptID, expectedRevision: second.revision, nowMs: 3_100)
    _ = try watch.confirmSet(token: UUID(), occurrenceID: slots[1], values: lift(7), nowMs: 3_200)
    _ = try watch.addSet(
        token: UUID(), performedExerciseID: done.exercises[0].performedExerciseID, kind: .working, nowMs: 3_300)
    _ = try watch.finishWorkout(token: UUID(), workoutID: done.workoutID, nowMs: 5_000)
    try watch.recordSessionFigures(workoutID: done.workoutID, HealthMarks.figures, nowMs: 5_100)
    let open = try startNext(watch, nowMs: 6_000)
    _ = try watch.confirmSet(
        token: UUID(), occurrenceID: open.exercises[0].slots[0].occurrenceID, values: lift(6), nowMs: 7_000)
    try syncOperations(watch, phone)
    try phone.saveWorkout(
        WorkoutDetails(id: workout.id, name: "Day 1", lines: [WorkoutLine(PlanSample.press), WorkoutLine(PlanSample.squat)]),
        nowMs: 8_000)

    let runs = [UUID(), UUID(), UUID()]
    try phone.recordHealthRunsConnected(nowMs: 8_100)
    try phone.commitHealthRuns(healthPage(runs), nowMs: 8_200)
    try phone.commitHealthRuns(HealthRunPage(added: [], deleted: [runs[2]], anchor: HealthMarks.anchor), nowMs: 8_300)
    try phone.recordHealthRunImport(nowMs: 8_400)
    let pair = RunPair(runs[0], runs[1])
    try phone.settleRunPair(pair, as: .separate, nowMs: 8_500)
    try phone.rateRun(
        runs[0], recordings: try XCTUnwrap(try runEfforts(phone).recordings(runs[0])), effort: 6, nowMs: 8_600)
    try phone.rateWorkout(done.workoutID, effort: 7, nowMs: 8_700)

    let bjjID = UUID()
    _ = try phone.logBJJSession(
        bjjID, BJJEntry(startedAtMs: 1_000, style: .gi, classMinutes: 60, sparringMinutes: 20), nowMs: 10_000_000)
    _ = try phone.editBJJSession(
        bjjID, from: 1, to: BJJEntry(startedAtMs: 1_000, style: .gi, classMinutes: 60, sparringMinutes: 30), nowMs: 10_001_000)
    let removed = UUID()
    _ = try phone.logBJJSession(
        removed, BJJEntry(startedAtMs: 2_000, style: .noGi, classMinutes: 45, sparringMinutes: 10), nowMs: 10_000_000)
    _ = try phone.deleteBJJSession(removed, from: 1, nowMs: 10_002_000)
    return PhoneHistory(finishedID: done.workoutID, openID: open.workoutID, runs: runs, pair: pair, bjjID: bjjID)
}

func runEfforts(_ phone: AppDatabase) throws -> RunEfforts {
    let read = try phone.healthRunsRead()
    return RunEfforts(
        ledger: RunLedger(runs: read.runs, decisions: read.decisions), decisions: read.decisions,
        answers: try phone.sessionEfforts().recordings)
}

/// Two recordings at the same time and a third that Health removes later.
func healthPage(_ runs: [UUID]) -> HealthRunPage {
    let added = runs.enumerated().map { index, id -> HealthRunSample in
        HealthRunSample(
            healthUUID: id, activity: .running, sourceName: index == 2 ? HealthMarks.removedSource : HealthMarks.source,
            sourceBundle: HealthMarks.bundle, device: nil, startedAtMs: 1_000_000 + Int64(index) * 1_000,
            endedAtMs: 2_800_000 + Int64(index) * 1_000, durationSeconds: 1_800, distanceMeters: 5_000,
            averageHeartRate: 151, activeEnergyKilocalories: 402, isIndoor: nil)
    }
    return HealthRunPage(added: added, deleted: [], anchor: HealthMarks.anchor)
}
