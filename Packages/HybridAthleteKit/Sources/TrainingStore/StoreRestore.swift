import Foundation
import GRDB

// F3-05: making a backup, and putting another store in place of the phone's. A restore has two parts.
// `prepare…` builds the new store beside the live one and checks it in every way there is; the live store
// is only read. `install` puts it in use, after the owner has seen what it holds and agreed.

/// A backup, ready to be written where the owner chooses.
public struct BackupFile: Equatable, Sendable {
    public let data: Data
    public let contents: StoreContents
}

/// A store that passed every check and waits for the owner's answer.
public struct PreparedRestore: Equatable, Sendable {
    public let contents: StoreContents
    /// When the backup was made, or the kept store replaced.
    public let dateMs: Int64
    /// What is on the phone now. Nil when the store in use cannot be read.
    public let onThisPhone: StoreContents?
    let candidate: URL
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

    /// After this every call fails, so nothing more is written to a store that was replaced.
    func closeForGood() throws { try dbQueue.close() }
}

extension StoreFiles {
    // MARK: Backup

    /// The live store is read once and never written. A copy that a restore would refuse is refused here
    /// already, so no file is made that cannot be opened again. Throws a `BackupProblem`.
    public func makeBackup(
        of store: AppDatabase, code: RecoveryCode, cipher: any BackupCipher, app: String,
        nowMs: Int64 = WallClock.nowMs()
    ) throws -> BackupFile {
        defer { try? FileManager.default.removeItem(at: workURL.appendingPathComponent("backup")) }
        do {
            guard store.identity.role == .phone else { throw StoreError.invalid("only the phone makes a backup") }
            let work = try makeWorkFolder("backup")
            let whole = work.appendingPathComponent("whole.sqlite")
            let clean = work.appendingPathComponent("clean.sqlite")
            try AppDatabase.copy(store.dbQueue, to: whole)
            try atStep(.backupCopied)
            try Self.withDatabase(whole) { queue -> Void in
                try queue.write { db -> Void in try AppDatabase.removeHealthValues(db) }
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
            let database = try Data(contentsOf: clean)
            let manifest = BackupManifest(
                format: Int(BackupEnvelope.format), app: app, migrations: migrations, createdAtMs: nowMs, counts: counts,
                databaseBytes: database.count, databaseHash: cipher.hash(database))
            let file = try BackupEnvelope.seal(manifest, database, code: code, cipher: cipher)
            // Read back before anyone relies on it.
            guard try BackupEnvelope.open(file, code: code, cipher: cipher) == (manifest, database) else {
                throw BackupProblem.failed
            }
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
        try prepare(replacing: live) { candidate in
            let (manifest, database) = try BackupEnvelope.open(file, code: code, cipher: cipher)
            try atStep(.restoreOpened)
            try database.write(to: candidate)
            try atStep(.restoreWritten)
            return (dateMs: manifest.createdAtMs, manifest: manifest)
        }
    }

    /// The same for a store an earlier restore replaced. It is copied, and stays where it is.
    public func prepareRestore(_ kept: KeptStore, replacing live: AppDatabase?) throws -> PreparedRestore {
        try prepare(replacing: live) { candidate in
            let source = databaseURL(kept.name)
            guard FileManager.default.fileExists(atPath: source.path) else { throw BackupProblem.damaged }
            try atStep(.restoreOpened)
            try Self.withDatabase(source) { queue -> Void in try AppDatabase.copy(queue, to: candidate) }
            try atStep(.restoreWritten)
            return (dateMs: kept.replacedAtMs, manifest: nil)
        }
    }

    private func prepare(
        replacing live: AppDatabase?, _ write: (URL) throws -> (dateMs: Int64, manifest: BackupManifest?)
    ) throws -> PreparedRestore {
        do {
            let work = try makeWorkFolder("restore")
            let candidate = work.appendingPathComponent("candidate.sqlite")
            let (dateMs, manifest) = try write(candidate)
            let old = Replaced(live, at: try? currentPath())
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
                    try Self.becomeNewStore(db, replacing: old)
                }
            }
            try atStep(.restoreUpgraded)
            let contents = try readAsTheAppDoes(candidate, in: work)
            try atStep(.restoreTried)
            return PreparedRestore(
                contents: contents, dateMs: dateMs, onThisPhone: try? live?.contents(), candidate: candidate)
        } catch {
            discardPreparedRestore()
            if let problem = error as? StoreError, case .corruptRecord = problem { throw BackupProblem.damaged }
            throw BackupProblem(error)
        }
    }

    /// The owner said no, or the restore failed: the plain copy goes.
    public func discardPreparedRestore() {
        try? FileManager.default.removeItem(at: workURL.appendingPathComponent("restore"))
    }

    // MARK: Restore, second part

    /// Puts the prepared store in use and keeps the old one. If this throws (a `BackupProblem`), the old
    /// store is in use as before and still open. Otherwise `live` is closed, and the app must be opened
    /// again to use the new store.
    public func install(_ prepared: PreparedRestore, closing live: AppDatabase?, nowMs: Int64 = WallClock.nowMs()) throws {
        defer { discardPreparedRestore() }
        do {
            try putInUse(prepared.candidate, nowMs: nowMs)
        } catch {
            throw BackupProblem(error)
        }
        // What still arrives for the old store between the switch and this is in the kept store. The
        // watch offers it again: its receipt is from a replaced store.
        try? live?.closeForGood()
    }

    // MARK: Steps

    /// Who the store is that gives way, as far as it can be read.
    private struct Replaced {
        var installationID: UUID?
        var epochs: [UUID] = []
        var runsConnectedAtMs: Int64?

        /// From the open store or, when it did not open, from its file.
        init(_ live: AppDatabase?, at path: String?) {
            if let live {
                read(live.dbQueue)
            } else if let path {
                var configuration = Configuration()
                configuration.readonly = true
                if let queue = try? DatabaseQueue(path: path, configuration: configuration) { read(queue) }
            }
        }

        /// Each part by itself: a store of an older build has no replaced stores, a damaged one may lack any.
        private mutating func read(_ queue: DatabaseQueue) {
            let identity = try? queue.read { db -> (UUID, UUID)? in
                guard let row = try Row.fetchOne(
                    db, sql: "SELECT installation_id, database_epoch FROM installation WHERE id = 1")
                else { return nil }
                return (try uuid(row, "installation_id"), try uuid(row, "database_epoch"))
            }
            epochs = (try? queue.read { db -> [UUID] in try AppDatabase.replacedPhoneEpochs(db) }) ?? []
            if let identity {
                installationID = identity.0
                epochs.append(identity.1)
            }
            runsConnectedAtMs = try? queue.read { db -> Int64? in
                try Int64.fetchOne(db, sql: "SELECT connected_at_ms FROM health_run_import WHERE id = 1")
            }
        }
    }

    /// Opens a plain copy, or a kept store, for `body` and closes it. No temporary file is written.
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
    /// watch has acknowledged. Whether Health has asked its question is a fact of this phone.
    private static func becomeNewStore(_ db: Database, replacing old: Replaced) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT database_epoch FROM installation WHERE id = 1") else {
            throw BackupProblem.damaged
        }
        try AppDatabase.addReplacedPhoneEpoch(db, try uuid(row, "database_epoch"))
        for epoch in old.epochs { try AppDatabase.addReplacedPhoneEpoch(db, epoch) }
        let installationID = old.installationID ?? UUID()
        let epoch = UUID()
        try db.execute(
            sql: "UPDATE installation SET installation_id = ?, database_epoch = ? WHERE id = 1",
            arguments: [installationID.uuidString, epoch.uuidString])
        if let plan = try PlanPublishing.current(db) {
            let renewed = PlanSnapshot(
                phoneInstallationID: installationID, phoneEpoch: epoch, revision: plan.revision + 1, workouts: plan.workouts)
            try db.execute(
                sql: "UPDATE plan_outgoing SET revision = ?, body = ? WHERE id = 1",
                arguments: [renewed.revision, try BodyCoding.encode(renewed)])
            try AppDatabase.renewPairing(db)
        }
        try db.execute(
            sql: "UPDATE health_run_import SET connected_at_ms = COALESCE(?, connected_at_ms) WHERE id = 1",
            arguments: [old.runsConnectedAtMs])
    }

    /// Opens a copy of the candidate exactly as the next launch will, and reads what every screen reads. A
    /// copy, because opening it changes its journal mode and adds files beside it.
    private func readAsTheAppDoes(_ candidate: URL, in work: URL) throws -> StoreContents {
        let trial = work.appendingPathComponent("trial.sqlite")
        try FileManager.default.copyItem(at: candidate, to: trial)
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: trial.path + suffix) }
        }
        let store = try AppDatabase(path: trial.path, role: .phone)
        _ = try store.phoneStoreRead()
        _ = try store.planLibrary()
        _ = try store.planState()
        _ = try store.healthRunsRead()
        _ = try store.bjjSessions()
        _ = try store.sessionEfforts()
        let contents = try store.contents()
        try store.closeForGood()
        return contents
    }
}
