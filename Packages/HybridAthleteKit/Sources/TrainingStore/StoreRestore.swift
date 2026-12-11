import Foundation
import GRDB

// F3-05: making a backup, and putting another store in place of the phone's. A restore has two parts.
// `prepare…` builds the new store beside the live one and checks it in every way there is; the live store
// is only read. `install` puts it in use, after the owner has seen what it holds and agreed.

/// A backup, ready to be written where the owner chooses.
public struct BackupFile: Equatable, Sendable {
    /// Far more than years of training. The same for making one and for opening one.
    public static let largest = 200 * 1_024 * 1_024

    public let data: Data
    public let contents: StoreContents
}

/// A store that passed every check and waits for the owner's answer. The files are this preparation's
/// alone: another one, or its end, does not touch them.
public struct PreparedRestore: Equatable, Sendable {
    /// What was in use when it was prepared. It replaces that and nothing else.
    struct Replacing: Equatable, Sendable {
        /// Nil when the list of stores is damaged or gone.
        let current: String?
        /// Of the open store. Nil when it did not open.
        let epoch: UUID?
    }

    public let contents: StoreContents
    /// When the backup was made, or the kept store replaced.
    public let dateMs: Int64
    /// What is on the phone now. Nil when the store in use cannot be read.
    public let onThisPhone: StoreContents?
    let replacing: Replacing
    /// Its own, from the moment it is in use.
    let epoch: UUID
    let work: URL
    /// The switch for planned runs on this phone when it was prepared.
    var plannedRunsAreOn: Bool?

    /// The app cannot tell which store was in use. The owner is told so before this one is.
    public var isListDamaged: Bool { replacing.current == nil }
    var candidate: URL { Self.candidate(in: work) }

    static func candidate(in work: URL) -> URL { work.appendingPathComponent("candidate.sqlite") }
}

extension BackupProblem {
    /// What went wrong, in the few kinds the owner can act on. Never the error's own text.
    init(_ error: any Error) {
        if let problem = error as? BackupProblem {
            self = problem
        } else if let error = error as? DatabaseError {
            switch error.resultCode {
            case .SQLITE_FULL: self = .noSpace
            case .SQLITE_CORRUPT, .SQLITE_NOTADB: self = .damaged
            default: self = .failed
            }
        } else if let error = error as? POSIXError, error.code == .ENOSPC {
            self = .noSpace
        } else if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace {
            self = .noSpace
        } else {
            self = .failed
        }
    }
}

extension AppDatabase {
    public func contents() throws -> StoreContents {
        try dbQueue.read { db -> StoreContents in try StoreContents.read(db) }
    }

    /// After this every call throws, from any thread, so nothing more is written to a store that was replaced.
    func closeForGood() { dbQueue.close() }
}

extension StoreFiles {
    // MARK: Backup

    /// The live store is read once and never written. A copy that a restore would refuse is refused here
    /// already, so no file is made that cannot be opened again. Throws a `BackupProblem`.
    public func makeBackup(
        of store: AppDatabase, code: RecoveryCode, cipher: any BackupCipher, app: String,
        nowMs: Int64 = WallClock.nowMs()
    ) throws -> BackupFile {
        do {
            guard store.identity.role == .phone else { throw StoreError.invalid("only the phone makes a backup") }
            removePlainCopies()
            let work = try makeWorkFolder("backup")
            defer { endWork(work) }
            let whole = work.appendingPathComponent("whole.sqlite")
            let clean = work.appendingPathComponent("clean.sqlite")
            try AppDatabase.copy(store.dbQueue, to: whole)
            try atStep(.backupCopied)
            try Self.withDatabase(whole) { queue -> Void in
                try queue.write { db -> Void in
                    try AppDatabase.requireListedTables(db)
                    try AppDatabase.removeHealthValues(db)
                }
                try atStep(.backupCleaned)
                try AppDatabase.copy(queue, to: clean)
            }
            try atStep(.backupCopiedClean)
            let (migrations, counts, contents) = try Self.withDatabase(clean) { queue -> ([String], [String: Int64], StoreContents) in
                try queue.read { db -> ([String], [String: Int64], StoreContents) in
                    try AppDatabase.requireIntact(db)
                    try AppDatabase.requireGuards(db)
                    return (try Self.migrations(db), try AppDatabase.rowCounts(db), try StoreContents.read(db))
                }
            }
            // Before the whole of it is in memory, and again before it is there twice more.
            guard let size = try FileManager.default.attributesOfItem(atPath: clean.path)[.size] as? NSNumber else {
                throw BackupProblem.failed
            }
            guard size.intValue <= largestFile else { throw BackupProblem.tooLarge }
            let database = try Data(contentsOf: clean)
            let manifest = BackupManifest(
                format: Int(BackupEnvelope.format), app: app, migrations: migrations, createdAtMs: nowMs, counts: counts,
                databaseBytes: database.count, databaseHash: cipher.hash(database))
            guard try BackupEnvelope.expectedBytes(manifest) <= largestFile else { throw BackupProblem.tooLarge }
            let file = try BackupEnvelope.seal(manifest, database, code: code, cipher: cipher)
            // Read back before anyone relies on it.
            guard try BackupEnvelope.open(file, code: code, cipher: cipher) == (manifest, database) else {
                throw BackupProblem.failed
            }
            guard file.count <= largestFile else { throw BackupProblem.tooLarge }
            try atStep(.backupSealed)
            return BackupFile(data: file, contents: contents)
        } catch {
            throw BackupProblem(error)
        }
    }

    // MARK: Restore, first part

    /// Opens a backup and prepares its store. `live` is the store in use; nil when it did not open.
    /// Throws a `BackupProblem`.
    public func prepareRestore(
        _ file: Data, code: RecoveryCode, cipher: any BackupCipher, replacing live: AppDatabase?
    ) throws -> PreparedRestore {
        try prepare(replacing: live) { _, candidate in
            guard file.count <= largestFile else { throw BackupProblem.tooLarge }
            let (manifest, database) = try BackupEnvelope.open(file, code: code, cipher: cipher)
            try atStep(.restoreOpened)
            try database.write(to: candidate)
            try atStep(.restoreWritten)
            return (dateMs: manifest.createdAtMs, manifest: manifest)
        }
    }

    /// The same for a store that is here and not in use. It is copied, and stays as it is.
    public func prepareRestore(_ kept: KeptStore, replacing live: AppDatabase?) throws -> PreparedRestore {
        try prepare(replacing: live) { work, candidate in
            guard FileManager.default.fileExists(atPath: databaseURL(kept.name).path) else { throw BackupProblem.damaged }
            try atStep(.restoreOpened)
            try withClosedStore(kept.name, live, in: work) { queue -> Void in try AppDatabase.copy(queue, to: candidate) }
            try atStep(.restoreWritten)
            return (dateMs: kept.replacedAtMs, manifest: nil)
        }
    }

    private func prepare(
        replacing live: AppDatabase?, _ write: (URL, URL) throws -> (dateMs: Int64, manifest: BackupManifest?)
    ) throws -> PreparedRestore {
        var made: URL?
        do {
            removePlainCopies()
            let replacing = try inUse(live)
            let work = try makeWorkFolder("restore")
            made = work
            let candidate = PreparedRestore.candidate(in: work)
            let (dateMs, manifest) = try write(work, candidate)
            let old = try replaced(live, replacing, in: work)
            let epoch = UUID()
            try Self.withDatabase(candidate) { queue -> Void in
                try queue.read { db -> Void in
                    try Self.requireKnownSchema(db)
                    try AppDatabase.requireIntact(db)
                    if let manifest {
                        guard try AppDatabase.rowCounts(db) == manifest.counts, try Self.migrations(db) == manifest.migrations
                        else { throw BackupProblem.damaged }
                    }
                }
                try atStep(.restoreChecked)
                try AppDatabase.migrator.migrate(queue)
                try queue.write { db -> Void in
                    try AppDatabase.requireIntact(db)
                    try AppDatabase.requireGuards(db)
                    try Self.becomeNewStore(db, epoch: epoch, replacing: old)
                }
            }
            try atStep(.restoreUpgraded)
            let contents = try readAsTheAppDoes(candidate, in: work)
            try atStep(.restoreTried)
            return PreparedRestore(
                contents: contents, dateMs: dateMs, onThisPhone: try? live?.contents(), replacing: replacing,
                epoch: epoch, work: work, plannedRunsAreOn: old.plannedRunsAreOn)
        } catch {
            if let made { endWork(made) }
            if let problem = error as? StoreError, case .corruptRecord = problem { throw BackupProblem.damaged }
            throw BackupProblem(error)
        }
    }

    private func inUse(_ live: AppDatabase?) throws -> PreparedRestore.Replacing {
        PreparedRestore.Replacing(current: try recordIfWhole()?.current, epoch: live?.identity.databaseEpoch)
    }

    /// The owner said no, or the restore is over: this one's plain copy goes.
    public func discard(_ prepared: PreparedRestore) { endWork(prepared.work) }

    // MARK: Restore, second part

    /// Puts the prepared store in use and keeps the old one. If this throws (a `BackupProblem`), the old
    /// store is in use as before and still open. Otherwise `live` is closed, whatever the result, and the
    /// app must be opened again.
    @discardableResult
    public func install(
        _ prepared: PreparedRestore, closing live: AppDatabase?, nowMs: Int64 = WallClock.nowMs()
    ) throws -> RestoreResult {
        Self.switching.lock(waiting: calls.waits)
        defer { Self.switching.unlock() }
        defer { discard(prepared) }
        let result: RestoreResult
        do {
            guard try inUse(live) == prepared.replacing else {
                throw StoreError.conflict("it was prepared to replace another store")
            }
            // The owner may have used the switch since the preview. Every write of it waits for `switching`, and
            // finds the old store closed after this. A store that cannot be read says nothing.
            if let isOn = try? live?.plannedRunsAreOn(), isOn != prepared.plannedRunsAreOn {
                try Self.withDatabase(prepared.candidate) { queue -> Void in
                    try queue.write { db -> Void in try AppDatabase.takePlannedRunSwitch(db, isOn: isOn) }
                }
            }
            result = try putInUse(
                prepared.candidate, epoch: prepared.epoch, overDamagedList: prepared.isListDamaged, nowMs: nowMs)
        } catch {
            throw BackupProblem(error)
        }
        // What still arrives for the old store between the switch and this is in the kept store. The
        // watch offers it again: its receipt is from a replaced store.
        live?.closeForGood()
        return result
    }

    // MARK: Steps

    /// Who the store is that gives way, as far as it can be read.
    private struct Replaced {
        var installationID: UUID?
        var epochs: [UUID] = []
        var runsConnectedAtMs: Int64?
        /// F4-05. Nil when the switch was never turned on.
        var plannedRunsAreOn: Bool?

        /// Each part by itself: a store of an older build has no replaced stores, a damaged one may lack any.
        mutating func add(_ queue: any StoreAccess) {
            let identity = try? queue.read { db -> (UUID, UUID)? in
                guard let row = try Row.fetchOne(
                    db, sql: "SELECT installation_id, database_epoch FROM installation WHERE id = 1")
                else { return nil }
                return (try uuid(row, "installation_id"), try uuid(row, "database_epoch"))
            }
            epochs += (try? queue.read { db -> [UUID] in try AppDatabase.replacedPhoneEpochs(db) }) ?? []
            if let identity {
                installationID = installationID ?? identity.0
                epochs.append(identity.1)
            }
            let connected = try? queue.read { db -> Int64? in
                try Int64.fetchOne(db, sql: "SELECT connected_at_ms FROM health_run_import WHERE id = 1")
            }
            runsConnectedAtMs = runsConnectedAtMs ?? connected
            let isOn = try? queue.read { db -> Bool? in try AppDatabase.plannedRunsAreOn(db) }
            plannedRunsAreOn = plannedRunsAreOn ?? isOn
        }
    }

    /// From the open store. When it did not open, from its files; with a damaged list from every store
    /// here, because one of them was in use and all of them are this phone's.
    private func replaced(_ live: AppDatabase?, _ replacing: PreparedRestore.Replacing, in work: URL) throws -> Replaced {
        var old = Replaced()
        if let live {
            // `add` takes what it can read. From a closed store that is nothing, and this phone's identity would be lost.
            try live.dbQueue.writeWithoutTransaction { _ -> Void in }
            old.add(live.dbQueue)
            return old
        }
        let names = try replacing.current.map { name -> [String] in [name] } ?? storeNames()
        old.epochs += names.compactMap { name -> UUID? in Self.epoch(of: name) }
        for name in names where FileManager.default.fileExists(atPath: databaseURL(name).path) {
            do {
                try withClosedStore(name, live, in: work) { queue -> Void in old.add(queue) }
            } catch {
                // It is damaged: it says nothing. A full disk says nothing about the store.
                if BackupProblem(error) == .noSpace { throw error }
            }
        }
        return old
    }

    /// Reads a store nobody has open through a copy, so that its own files, its log included, stay as they
    /// are. The store that is open is refused, whatever the list says: file and log, copied one after the
    /// other while it is written, can be of two moments.
    private func withClosedStore<T>(
        _ name: String, _ live: AppDatabase?, in work: URL, _ body: (DatabaseQueue) throws -> T
    ) throws -> T {
        guard live?.dbQueue.path != databaseURL(name).path else { throw StoreError.conflict("the store is open") }
        let files = FileManager.default
        let copy = work.appendingPathComponent("closed-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? files.removeItem(atPath: copy.path + suffix) } }
        let source = databaseURL(name).path
        for suffix in ["", "-wal"] where files.fileExists(atPath: source + suffix) {
            try files.copyItem(atPath: source + suffix, toPath: copy.path + suffix)
        }
        return try Self.withDatabase(copy, body)
    }

    /// Opens a plain copy for `body` and closes it. No temporary file is written.
    private static func withDatabase<T>(_ url: URL, _ body: (DatabaseQueue) throws -> T) throws -> T {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA temp_store = MEMORY") }
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        let result: T
        do {
            result = try body(queue)
        } catch {
            try? queue.close()
            throw error
        }
        try queue.close()
        return result
    }

    private static func migrations(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
    }

    private static func requireKnownSchema(_ db: Database) throws {
        guard try Set(migrations(db)).isSubset(of: AppDatabase.migrator.migrations) else {
            throw BackupProblem.newerVersion
        }
        guard try String.fetchOne(db, sql: "SELECT role FROM installation WHERE id = 1") == DeviceRole.phone.rawValue else {
            throw BackupProblem.notABackup
        }
    }

    /// The store is now this installation's, with an epoch of its own, and replaces every store it
    /// descends from and the one in use. Its plan goes out under that identity, as a new revision that no
    /// watch has acknowledged. Whether Health has asked its question, and whether runs go to the Workout app, are
    /// facts of this phone.
    private static func becomeNewStore(_ db: Database, epoch: UUID, replacing old: Replaced) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT database_epoch FROM installation WHERE id = 1") else {
            throw BackupProblem.damaged
        }
        try AppDatabase.addReplacedPhoneEpoch(db, try uuid(row, "database_epoch"))
        for epoch in old.epochs { try AppDatabase.addReplacedPhoneEpoch(db, epoch) }
        let installationID = old.installationID ?? UUID()
        try db.execute(
            sql: "UPDATE installation SET installation_id = ?, database_epoch = ? WHERE id = 1",
            arguments: [installationID.uuidString, epoch.uuidString])
        if let plan = try PlanPublishing.current(db) {
            var renewed = PlanSnapshot(
                phoneInstallationID: installationID, phoneEpoch: epoch, revision: plan.revision + 1, workouts: plan.workouts,
                alternatives: plan.alternatives)
            // F3-03: they never stand in the plan's way, also not when only the mark takes their room.
            if try !PlanPublishing.fits(db, renewed) { renewed.alternatives = nil }
            try db.execute(
                sql: "UPDATE plan_outgoing SET revision = ?, body = ? WHERE id = 1",
                arguments: [renewed.revision, try BodyCoding.encode(renewed)])
            try AppDatabase.renewPairing(db)
        }
        try db.execute(
            sql: "UPDATE health_run_import SET connected_at_ms = COALESCE(?, connected_at_ms) WHERE id = 1",
            arguments: [old.runsConnectedAtMs])
        // F4-05: the Workout app is this phone's too, and may hold runs of the store that gives way. Without the
        // switch nothing would ever take them out.
        if let isOn = old.plannedRunsAreOn { try AppDatabase.takePlannedRunSwitch(db, isOn: isOn) }
    }

    /// Opens a copy of the candidate exactly as the next launch will, and reads what every screen reads. A
    /// copy, because opening it changes its journal mode and adds files beside it. Not the state for the
    /// watch: a plan that is too large for it, now that it says it was restored, is no reason to refuse the
    /// owner's history.
    private func readAsTheAppDoes(_ candidate: URL, in work: URL) throws -> StoreContents {
        let trial = work.appendingPathComponent("trial.sqlite")
        try FileManager.default.copyItem(at: candidate, to: trial)
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: trial.path + suffix) }
        }
        let store = try AppDatabase(path: trial.path, role: .phone)
        _ = try store.phoneStoreRead()
        _ = try store.planLibrary()
        _ = try store.trainingBlocks()
        // Every approval and every sync of planned runs reads the ended ones too.
        _ = try store.dbQueue.read { db -> [TrainingBlock] in try BlockRecords.blocks(db) }
        _ = try store.healthRunsRead()
        _ = try store.bjjSessions()
        _ = try store.sessionEfforts()
        _ = try store.blockReviewAnswers()
        _ = try store.typicalEffort()
        let contents = try store.contents()
        store.closeForGood()
        return contents
    }
}
