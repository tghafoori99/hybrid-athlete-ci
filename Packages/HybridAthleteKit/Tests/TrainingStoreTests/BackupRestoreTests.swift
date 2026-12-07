import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// F3-05, part A, on a host and with the toy cipher: the file's content, the restore, and every moment at
/// which either can fail or stop. A full disk is injected as an error, not made.
final class BackupRestoreTests: XCTestCase {
    private var dir: PlanFolder!
    private var phone: BackupPhone!
    private var watch: AppDatabase!
    private var history: PhoneHistory!

    override func setUpWithError() throws {
        dir = try PlanFolder()
        phone = try BackupPhone(dir.url.appendingPathComponent("phone"))
        watch = try dir.open("watch", .watch)
        history = try fillPhone(phone.store, watch)
    }

    override func tearDownWithError() throws {
        phone = nil
        watch = nil
        dir = nil
    }

    private func problem(_ body: () throws -> Void) -> BackupProblem? {
        do {
            try body()
            return nil
        } catch {
            return error as? BackupProblem
        }
    }

    /// The database inside a backup.
    private func inside(_ file: Data) throws -> (bytes: Data, queue: DatabaseQueue) {
        let database = try BackupEnvelope.open(file, code: phone.code, cipher: phone.cipher).1
        let url = dir.url.appendingPathComponent("inside \(UUID().uuidString).sqlite")
        try database.write(to: url)
        return (bytes: database, queue: try DatabaseQueue(path: url.path))
    }

    /// A backup whose database was changed before it was sealed, with a manifest that fits.
    private func forged(_ file: Data, _ sql: String) throws -> Data {
        let (manifest, database) = try BackupEnvelope.open(file, code: phone.code, cipher: phone.cipher)
        let url = dir.url.appendingPathComponent("forged \(UUID().uuidString).sqlite")
        try database.write(to: url)
        let queue = try DatabaseQueue(path: url.path)
        try queue.writeWithoutTransaction { db -> Void in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: sql)
        }
        let migrations = try queue.read { db -> [String] in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        let counts = try queue.read { db -> [String: Int64] in try AppDatabase.rowCounts(db) }
        try queue.close()
        let changed = try Data(contentsOf: url)
        let fitting = BackupManifest(
            format: 1, app: manifest.app, migrations: migrations, createdAtMs: manifest.createdAtMs, counts: counts,
            databaseBytes: changed.count, databaseHash: phone.cipher.hash(changed))
        return try BackupEnvelope.seal(fitting, changed, code: phone.code, cipher: phone.cipher)
    }

    /// Without the empty folder for plain copies.
    private var storePaths: [String] { phone.paths.filter { path -> Bool in path != "work" } }

    // MARK: What the file holds

    /// R4: in the bytes, so also in what SQLite no longer shows.
    func testNoValueFromHealthIsAnywhereInTheBackup() throws {
        var live = Data()
        let path = try phone.files.currentPath()
        for suffix in ["", "-wal"] { live.append(try Data(contentsOf: URL(fileURLWithPath: path + suffix))) }
        for mark in HealthMarks.all where mark.name != "removed source" {
            XCTAssertNotNil(live.range(of: mark.bytes), "the live store has the \(mark.name)")
        }
        let (bytes, queue) = try inside(try phone.backup())
        for mark in HealthMarks.all { XCTAssertNil(bytes.range(of: mark.bytes), mark.name) }
        try queue.read { db -> Void in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM health_run"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM session_figures"), 0)
            XCTAssertEqual(
                try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM health_run_import
                    WHERE connected_at_ms IS NULL AND anchor IS NULL AND last_import_at_ms IS NULL
                    """), 1)
            XCTAssertEqual(
                try Int.fetchAll(db, sql: "SELECT length(body) FROM operation_inbox WHERE kind = 'sessionFigures'"), [0])
            XCTAssertEqual(
                try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM operation_inbox WHERE kind <> 'sessionFigures' AND length(body) = 0"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA freelist_count"), 0)
        }
        XCTAssertNotNil(bytes.range(of: Data("Day 1".utf8)), "the owner's own words are there")
    }

    /// R4, for whoever adds a table: it must be listed, after a decision about values from Health.
    func testEveryTableIsListedForTheBackup() throws {
        let counts = try phone.store.dbQueue.read { db -> [String: Int64] in try AppDatabase.rowCounts(db) }
        XCTAssertEqual(Set(counts.keys), BackupTables.copied.union(BackupTables.withHealthValues))
        XCTAssertTrue(BackupTables.copied.isDisjoint(with: BackupTables.withHealthValues))
    }

    /// R1: a backup only reads the live store. R5: no plain copy stays, and the code is not in the file.
    func testABackupChangesNothingAndLeavesNoCopy() throws {
        let before = try dumpAll(phone.store)
        let paths = storePaths
        let file = try phone.files.makeBackup(
            of: phone.store, code: phone.code, cipher: phone.cipher, app: "1.0 (1)", nowMs: 5_000)
        XCTAssertEqual(try dumpAll(phone.store), before)
        XCTAssertEqual(storePaths, paths)
        XCTAssertEqual(phone.hook.steps, BackupStep.backup)
        XCTAssertEqual(file.contents, StoreContents(workouts: 2, bjjSessions: 1))
        XCTAssertEqual(try phone.store.contents(), file.contents)
        let (manifest, database) = try BackupEnvelope.open(file.data, code: phone.code, cipher: phone.cipher)
        for data in [file.data, database] {
            XCTAssertNil(data.range(of: phone.code.secret))
            XCTAssertNil(data.range(of: Data(phone.code.text.utf8)))
        }
        XCTAssertEqual(manifest.app, "1.0 (1)")
        XCTAssertEqual(manifest.createdAtMs, 5_000)
        XCTAssertEqual(manifest.migrations.last, "v13-recovery")
        XCTAssertEqual(manifest.counts["workout"], 2)
        XCTAssertEqual(manifest.counts["health_run"], 0)
        let found = problem {
            _ = try phone.files.makeBackup(of: watch, code: phone.code, cipher: phone.cipher, app: "")
        }
        XCTAssertEqual(found, .failed, "only the phone's store")
    }

    // MARK: A restore

    /// R2: every row of every table the owner's data is in, and every figure the screens work out.
    func testARestoredStoreHoldsAndReadsTheSame() throws {
        let old: AppDatabase = phone.store
        let rows = try dumpAll(old)
        let read = try old.phoneStoreRead()
        let library = try old.planLibrary()
        let sessions = try old.bjjSessions()
        let efforts = try old.sessionEfforts()
        let decisions = try old.healthRunsRead().decisions
        let file = try phone.backup()

        // Later changes, which the restore takes back.
        try old.rateWorkout(history.finishedID, effort: 2, nowMs: 9_000)
        try old.saveExercise(PlanSample.pull, nowMs: 9_100)
        let prepared = try phone.prepare(file)
        XCTAssertEqual(prepared.dateMs, 5_000)
        XCTAssertEqual(prepared.contents, StoreContents(workouts: 2, bjjSessions: 1))
        XCTAssertEqual(prepared.onThisPhone, StoreContents(workouts: 2, bjjSessions: 1))
        try phone.files.install(prepared, closing: old, nowMs: 6_000)
        try phone.relaunch()

        let new: AppDatabase = phone.store
        let restored = try dumpAll(new)
        let changed: Set<String> = [
            "installation", "health_run", "health_run_import", "session_figures", "operation_inbox", "plan_outgoing",
            "plan_watch", "replaced_phone_epoch",
        ]
        XCTAssertEqual(Set(restored.keys), Set(rows.keys))
        for (table, before) in rows where !changed.contains(table) {
            XCTAssertEqual(restored[table], before, table)
        }
        XCTAssertEqual(restored["operation_inbox"]?.count, rows["operation_inbox"]?.count)

        var expected = read.workouts
        for index in expected.indices { expected[index].figures = nil }
        XCTAssertNotEqual(expected, read.workouts, "there were figures")
        let after = try new.phoneStoreRead()
        XCTAssertEqual(after.workouts, expected)
        XCTAssertEqual(after.plans, read.plans)
        XCTAssertEqual(after.sync, read.sync)
        XCTAssertEqual(try new.summary(workoutID: history.finishedID).totalReps, 16, "9 corrected and 7 logged again")
        XCTAssertNotNil(try new.summary(workoutID: history.finishedID).volumeGramReps)
        XCTAssertEqual(try new.planLibrary().workouts, library.workouts)
        XCTAssertEqual(try new.planLibrary().exercises, library.exercises)
        XCTAssertEqual(try new.bjjSessions(), sessions)
        XCTAssertEqual(try new.sessionEfforts(), efforts)
        XCTAssertEqual(try new.healthRunsRead().decisions, decisions)
        XCTAssertNoThrow(try new.saveExercise(PlanSample.pull, nowMs: 10_000), "it goes on")
    }

    /// The owner's answer about two recordings and the effort of a run apply again after the next import.
    func testWhatBelongsToARunAttachesAgainAfterTheNextImport() throws {
        let runs = try phone.store.healthRunsRead().runs
        XCTAssertEqual(try runEfforts(phone.store).effort(history.runs[0]), 6)
        try phone.restore(try phone.backup())
        let empty = try phone.store.healthRunsRead()
        XCTAssertEqual(empty.runs, [])
        XCTAssertEqual(empty.status.connectedAtMs, 8_100, "this phone was connected already")
        XCTAssertNil(empty.status.anchor, "so that everything is read again")
        try phone.store.commitHealthRuns(healthPage(Array(history.runs.prefix(2))), nowMs: 8_200)
        XCTAssertEqual(try phone.store.healthRunsRead().runs, runs)
        XCTAssertEqual(try phone.store.healthRunsRead().decisions, [history.pair: .separate])
        XCTAssertEqual(try runEfforts(phone.store).effort(history.runs[0]), 6)
        XCTAssertNil(try runEfforts(phone.store).effort(history.runs[1]))
    }

    func testARestoredStoreIsAnotherDatabaseOfTheSamePhone() throws {
        let old = phone.store.identity
        let plan = try waitingSnapshot(phone.store)
        let pairing = try phoneState(phone.store).pairingID
        XCTAssertNil(try phone.store.phoneHoldings(), "nothing to say before a restore")
        try phone.restore(try phone.backup())
        let new = phone.store.identity
        XCTAssertEqual(new.installationID, old.installationID)
        XCTAssertNotEqual(new.databaseEpoch, old.databaseEpoch)
        let sent = try waitingSnapshot(phone.store)
        XCTAssertEqual(sent.phoneEpoch, new.databaseEpoch)
        XCTAssertEqual(sent.revision, plan.revision + 1)
        XCTAssertEqual(sent.workouts, plan.workouts)
        XCTAssertNotEqual(try phoneState(phone.store).pairingID, pairing)
        XCTAssertGreaterThan(try phone.store.planLibrary().waitingChanges, 0, "no watch has it yet")
        let holdings = try XCTUnwrap(try phone.store.phoneHoldings())
        XCTAssertEqual(holdings.replacedEpochs, [old.databaseEpoch])
        XCTAssertEqual(holdings.phoneEpoch, new.databaseEpoch)
        XCTAssertTrue(holdings.hasPlan)

        // On another phone: its own installation, and both stores are replaced.
        let other = try BackupPhone(dir.url.appendingPathComponent("other"))
        let fresh = other.store.identity
        let prepared = try other.files.prepareRestore(
            try phone.backup(), code: phone.code, cipher: phone.cipher, replacing: other.store)
        try other.files.install(prepared, closing: other.store)
        try other.relaunch()
        XCTAssertEqual(other.store.identity.installationID, fresh.installationID)
        let replaced = try XCTUnwrap(try other.store.phoneHoldings()).replacedEpochs
        XCTAssertEqual(Set(replaced), Set([old.databaseEpoch, new.databaseEpoch, fresh.databaseEpoch]))
        XCTAssertNil(try other.store.healthRunsRead().status.connectedAtMs, "Health has not asked on this phone")
    }

    // MARK: Refusals

    func testAWrongCodeADamagedFileAndANewerVersionChangeNothing() throws {
        let file = try phone.backup()
        let before = try dumpAll(phone.store)
        let path = try phone.files.currentPath()
        let wrong = try RecoveryCode.make(with: phone.cipher)
        let withWrongCode = problem {
            _ = try phone.files.prepareRestore(file, code: wrong, cipher: phone.cipher, replacing: phone.store)
        }
        XCTAssertEqual(withWrongCode, .wrongCode)

        var bytes = [UInt8](file)
        bytes[file.count / 2] ^= 4
        var cases: [(name: String, file: Data, expected: BackupProblem)] = [
            (name: "a changed byte", file: Data(bytes), expected: .damaged),
            (name: "half a file", file: Data(file.prefix(file.count / 2)), expected: .damaged),
            (name: "another file", file: Data("text".utf8), expected: .notABackup),
        ]
        let changes: [(name: String, sql: String, expected: BackupProblem)] = [
            (name: "a newer schema", sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99-later')",
             expected: .newerVersion),
            (name: "a watch's store", sql: "UPDATE installation SET role = 'watch'", expected: .notABackup),
            (name: "a missing guard", sql: "DROP TRIGGER set_attempt_no_delete", expected: .damaged),
            (name: "a weakened guard", sql: """
                DROP TRIGGER set_attempt_no_delete;
                CREATE TRIGGER set_attempt_no_delete BEFORE DELETE ON set_attempt WHEN 0
                BEGIN SELECT RAISE(ABORT, 'attempts are never deleted'); END;
                """, expected: .damaged),
            (name: "a broken reference", sql: """
                INSERT INTO gym_exercise (gym_id, exercise_id, confirmed_at_ms)
                VALUES ('00000000-0000-0000-0000-0000000000A1', 'press', 1)
                """, expected: .damaged),
        ]
        for change in changes {
            cases.append((name: change.name, file: try forged(file, change.sql), expected: change.expected))
        }
        // The counts of the manifest are not the database's.
        let (manifest, database) = try BackupEnvelope.open(file, code: phone.code, cipher: phone.cipher)
        var counts = manifest.counts
        counts["set_attempt"] = 99
        let miscounted = BackupManifest(
            format: 1, app: "", migrations: manifest.migrations, createdAtMs: 1, counts: counts,
            databaseBytes: manifest.databaseBytes, databaseHash: manifest.databaseHash)
        let sealed = try BackupEnvelope.seal(miscounted, database, code: phone.code, cipher: phone.cipher)
        cases.append((name: "other counts", file: sealed, expected: .damaged))

        for item in cases {
            let found = problem { _ = try phone.prepare(item.file) }
            XCTAssertEqual(found, item.expected, item.name)
            XCTAssertFalse(phone.paths.contains { path -> Bool in path.hasPrefix("work/") }, item.name)
        }
        XCTAssertEqual(try dumpAll(phone.store), before)
        XCTAssertEqual(try phone.files.currentPath(), path)
        XCTAssertNoThrow(try phone.store.saveExercise(PlanSample.pull, nowMs: 9_000), "the live store is open and whole")
    }

    /// A backup of an older build is upgraded on its way in.
    func testABackupOfAnOlderSchemaIsUpgraded() throws {
        let older = try forged(try phone.backup(), """
            DROP TRIGGER operation_outbox_settled_is_final;
            CREATE TRIGGER operation_outbox_settled_is_final BEFORE UPDATE ON operation_outbox
                WHEN OLD.status <> 'pending'
            BEGIN SELECT RAISE(ABORT, 'a settled operation never changes'); END;
            DROP TABLE replaced_phone_epoch;
            DELETE FROM grdb_migrations WHERE identifier = 'v13-recovery';
            """)
        let before = try phone.store.summary(workoutID: history.finishedID)
        try phone.restore(older)
        XCTAssertEqual(try phone.store.summary(workoutID: history.finishedID), before)
        XCTAssertEqual(try phone.store.launchSummary().appliedMigrations.last, "v13-recovery")
        XCTAssertEqual(try phone.store.phoneHoldings()?.replacedEpochs.count, 1)
    }

    /// The guards are compared by their words, so a store whose migrations ran in build 11's order passes.
    func testAStoreUpgradedThroughBuild11PassesTheCheckOfItsGuards() throws {
        let queue = try DatabaseQueue(path: dir.path("build 11"))
        try AppDatabase.migrator.migrate(queue, upTo: "v5-watch-health-workout")
        try upgradeToBuild11(queue)
        try AppDatabase.migrator.migrate(queue)
        XCTAssertNoThrow(try queue.read { db -> Void in try AppDatabase.requireGuards(db) })
    }

    // MARK: Failures and sudden stops

    private struct Injected: Error {}

    /// R1: whatever fails, and wherever, the live store is as it was and still in use.
    func testAFailureAtAnyStepLeavesTheLiveStoreInUseAndUnchanged() throws {
        let file = try phone.backup()
        let before = try dumpAll(phone.store)
        let paths = phone.paths
        let errors: [(error: any Error, expected: BackupProblem)] = [
            (error: Injected(), expected: .failed),
            (error: POSIXError(.ENOSPC), expected: .noSpace),
            (error: CocoaError(.fileWriteOutOfSpace), expected: .noSpace),
            (error: DatabaseError(resultCode: .SQLITE_FULL), expected: .noSpace),
        ]
        let steps = BackupStep.backup + BackupStep.prepare + BackupStep.install
        for (index, step) in steps.enumerated() {
            let injected = errors[index % errors.count]
            phone.hook.set { reached in
                if reached == step { throw injected.error }
            }
            let found = problem {
                if BackupStep.backup.contains(step) {
                    _ = try phone.backup()
                } else {
                    try phone.files.install(try phone.prepare(file), closing: phone.store, nowMs: 6_000)
                }
            }
            phone.hook.set(nil)
            XCTAssertEqual(found, injected.expected, step.rawValue)
            // A failed switch leaves the prepared copy to nobody: it goes too.
            XCTAssertEqual(phone.paths, paths, step.rawValue)
            XCTAssertEqual(try phone.files.keptStores(), [], step.rawValue)
            XCTAssertEqual(try dumpAll(phone.store), before, step.rawValue)
        }
        try phone.relaunch()
        XCTAssertEqual(try dumpAll(phone.store), before)
        XCTAssertNoThrow(try phone.restore(file), "and then it works")
    }

    /// R1, R5: the app stops at a step and is opened again. It has the old store, whole, or after the
    /// switch the new one; nothing between them, and no plain copy.
    func testAStopAtAnyStepOpensTheOldStoreOrTheNewOneAndNoCopyStays() throws {
        let file = try phone.backup()
        let before = try dumpAll(phone.store)
        let stops = dir.url.appendingPathComponent("stops")
        try FileManager.default.createDirectory(at: stops, withIntermediateDirectories: true)
        let folder = phone.folder
        phone.hook.set { step in
            try FileManager.default.copyItem(at: folder, to: stops.appendingPathComponent(step.rawValue))
        }
        _ = try phone.backup()
        try phone.files.install(try phone.prepare(file), closing: phone.store, nowMs: 6_000)
        phone.hook.set(nil)
        try phone.relaunch()
        let after = try dumpAll(phone.store)
        XCTAssertNotEqual(after["installation"], before["installation"])

        for step in BackupStep.allCases {
            let isSwitched = step == .switched
            let files = StoreFiles(folder: stops.appendingPathComponent(step.rawValue))
            let store = try BackupPhone.launch(files)
            XCTAssertEqual(try dumpAll(store), isSwitched ? after : before, step.rawValue)
            XCTAssertEqual(try files.keptStores().count, isSwitched ? 1 : 0, step.rawValue)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.workURL.path), step.rawValue)
            let names = try FileManager.default.contentsOfDirectory(atPath: files.folder.path)
            XCTAssertEqual(names.filter { name -> Bool in name.hasPrefix("store-") }.count, isSwitched ? 1 : 0, step.rawValue)
            // And once more: the mark of the new store is gone, the store is not.
            let again = try BackupPhone.launch(files)
            XCTAssertEqual(try dumpAll(again), isSwitched ? after : before, step.rawValue)
        }
    }

    /// A stop after the new folder was made and before anything was in it.
    func testAnEmptyFolderOfANewStoreDoesNotStopTheNextLaunch() throws {
        let before = try dumpAll(phone.store)
        let empty = phone.folder.appendingPathComponent("store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try phone.relaunch()
        XCTAssertEqual(try dumpAll(phone.store), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
    }

    func testCancellingAfterThePreviewRemovesTheCopyAndChangesNothing() throws {
        let file = try phone.backup()
        let before = try dumpAll(phone.store)
        _ = try phone.prepare(file)
        XCTAssertTrue(phone.paths.contains("work/restore/candidate.sqlite"))
        XCTAssertFalse(phone.paths.contains { path -> Bool in path.contains("trial") })
        phone.files.discardPreparedRestore()
        XCTAssertFalse(phone.paths.contains { path -> Bool in path.hasPrefix("work/") })
        XCTAssertEqual(try dumpAll(phone.store), before)
        XCTAssertEqual(try phone.files.keptStores(), [])
    }

    // MARK: The kept store

    /// The old store stays, whole, and can be put back; putting it back keeps the restored one too.
    func testTheOldStoreIsKeptAndCanBePutBack() throws {
        let file = try phone.backup()
        _ = try phone.store.logBJJSession(
            UUID(), BJJEntry(startedAtMs: 5_000, style: .gi, classMinutes: 30, sparringMinutes: 10), nowMs: 10_000_000)
        let old = try dumpAll(phone.store)
        let oldStore: AppDatabase = phone.store
        try phone.restore(file, nowMs: 6_000)
        XCTAssertThrowsError(try oldStore.saveExercise(PlanSample.pull), "closed: nothing more goes to the old store")
        XCTAssertEqual(try phone.store.contents().bjjSessions, 1)
        let kept = try XCTUnwrap(try phone.files.keptStores().first)
        XCTAssertEqual(kept.replacedAtMs, 6_000)

        let prepared = try phone.files.prepareRestore(kept, replacing: phone.store)
        XCTAssertEqual(prepared.contents.bjjSessions, 2)
        XCTAssertEqual(prepared.onThisPhone?.bjjSessions, 1)
        XCTAssertEqual(prepared.dateMs, 6_000)
        let restoredEpoch = phone.store.identity.databaseEpoch
        try phone.files.install(prepared, closing: phone.store, nowMs: 7_000)
        try phone.relaunch()
        let back = try dumpAll(phone.store)
        for table in ["workout", "set_attempt", "bjj_session", "bjj_session_revision", "session_figures", "health_run",
                      "health_run_import", "operation_inbox", "session_effort"] {
            XCTAssertEqual(back[table], old[table], table)
        }
        XCTAssertEqual(try phone.files.keptStores().map(\.replacedAtMs), [7_000, 6_000])
        XCTAssertTrue(try XCTUnwrap(try phone.store.phoneHoldings()).replacedEpochs.contains(restoredEpoch))
        // The very first store is still there as it was.
        let first = try AppDatabase(path: phone.files.databaseURL(StoreFiles.originalName).path, role: .phone)
        XCTAssertEqual(try dumpAll(first), old)
    }

    /// A list that cannot be read, or that is gone beside a restored store, opens nothing: no replaced
    /// store and no empty one.
    func testALostOrDamagedListOpensNoOtherStore() throws {
        try phone.restore(try phone.backup())
        let record = phone.files.recordURL
        let good = try Data(contentsOf: record)
        let paths = storePaths
        for bad in ["{}", "", "{\"format\":1,\"current\":\"../x\",\"kept\":[]}"] {
            try Data(bad.utf8).write(to: record)
            XCTAssertThrowsError(try phone.files.currentPath())
            phone.files.removeLeftovers()
            XCTAssertEqual(storePaths, paths)
        }
        try FileManager.default.removeItem(at: record)
        XCTAssertThrowsError(try phone.files.currentPath())
        try good.write(to: record)
        let path = try phone.files.currentPath()
        phone.store = try dir.open("elsewhere", .phone)
        try FileManager.default.removeItem(atPath: path)
        XCTAssertThrowsError(try phone.files.currentPath(), "a missing store is not a new one")
    }

    /// When the store does not open, a backup still comes in, and the damaged file is kept.
    func testARestoreWorksWhenTheLiveStoreDoesNotOpen() throws {
        let file = try phone.backup()
        let epoch = phone.store.identity.databaseEpoch
        let damaged = try BackupPhone(dir.url.appendingPathComponent("damaged"))
        let path = try damaged.files.currentPath()
        damaged.store = try dir.open("elsewhere", .phone)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        let rubbish = Data(repeating: 65, count: 8_192)
        try rubbish.write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try BackupPhone.launch(damaged.files))
        let prepared = try damaged.files.prepareRestore(file, code: phone.code, cipher: phone.cipher, replacing: nil)
        XCTAssertNil(prepared.onThisPhone)
        try damaged.files.install(prepared, closing: nil)
        try damaged.relaunch()
        XCTAssertEqual(try damaged.store.contents(), StoreContents(workouts: 2, bjjSessions: 1))
        XCTAssertEqual(try damaged.store.phoneHoldings()?.replacedEpochs, [epoch])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), rubbish, "kept as it was found")
        let kept = try XCTUnwrap(try damaged.files.keptStores().first)
        let found = problem { _ = try damaged.files.prepareRestore(kept, replacing: damaged.store) }
        XCTAssertEqual(found, .damaged)
    }
}
