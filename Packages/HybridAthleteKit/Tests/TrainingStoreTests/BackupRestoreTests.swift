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
        try queue.close()
        return try sealed(url, app: manifest.app, createdAtMs: manifest.createdAtMs)
    }

    /// The database at `url` as a backup, with a manifest that fits.
    private func sealed(_ url: URL, app: String = "1.0 (1)", createdAtMs: Int64 = 5_000) throws -> Data {
        let queue = try DatabaseQueue(path: url.path)
        let migrations = try queue.read { db -> [String] in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        let counts = try queue.read { db -> [String: Int64] in try AppDatabase.rowCounts(db) }
        try queue.close()
        let changed = try Data(contentsOf: url)
        let fitting = BackupManifest(
            format: 1, app: app, migrations: migrations, createdAtMs: createdAtMs, counts: counts,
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
        XCTAssertEqual(manifest.migrations.last, "v17-typical-effort")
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
            "plan_watch", "replaced_phone_epoch", "withheld_figures",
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
        let reordered = try changedGuard(file, [("WHEN OLD.status", "WHEN NOT OLD.status"), ("AND NOT (", "AND (")])
        let commented = try changedGuard(
            file, [(" AND NEW.wire = OLD.wire", " --\r AND NEW.wire = OLD.wire\n")])
        let literal = try changedGuard(file, [("NEW.status = 'pending'", "NEW.status = 'pen\"ding'")])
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
            (name: "a guard with its words in another order", sql: reordered, expected: .damaged),
            (name: "a guard with a part in a comment", sql: commented, expected: .damaged),
            (name: "a guard with another value in quotes", sql: literal, expected: .damaged),
            (name: "a trigger too many", sql: """
                CREATE TRIGGER later AFTER INSERT ON workout BEGIN DELETE FROM library_exercise; END;
                """, expected: .damaged),
            (name: "a table too many", sql: "CREATE TABLE later (value BLOB)", expected: .damaged),
            (name: "a broken reference", sql: """
                INSERT INTO gym_exercise (gym_id, exercise_id, confirmed_at_ms)
                VALUES ('00000000-0000-0000-0000-0000000000A1', 'press', 1)
                """, expected: .damaged),
            // Far ahead, so that it is the block in use on any day.
            (name: "a block without a plan", sql: """
                INSERT INTO training_block (block_id, start_day, weeks)
                VALUES ('00000000-0000-0000-0000-0000000000B1', 90787, 4)
                """, expected: .damaged),
            (name: "an ended block without a plan", sql: """
                INSERT INTO training_block (block_id, start_day, weeks)
                VALUES ('00000000-0000-0000-0000-0000000000B2', 4, 4);
                INSERT INTO training_block_end (block_id, last_day, ended_at_ms)
                VALUES ('00000000-0000-0000-0000-0000000000B2', 10, 1);
                """, expected: .damaged),
            // It has a name, which is all the block review reads of a plan.
            (name: "an ended block with a plan that cannot be read", sql: """
                INSERT INTO training_block (block_id, start_day, weeks)
                VALUES ('00000000-0000-0000-0000-0000000000B3', 4, 4);
                INSERT INTO training_block_gym_limit (version_id, weekday, minutes)
                VALUES ('x', 0, 60), ('x', 1, 60), ('x', 2, 60), ('x', 3, 60), ('x', 4, 60), ('x', 5, 60), ('x', 6, 60);
                INSERT INTO training_block_week (version_id, week, effort_low, effort_high)
                VALUES ('x', 1, 2, 3), ('x', 2, 2, 3), ('x', 3, 2, 3), ('x', 4, 2, 3);
                INSERT INTO training_block_version (version_id, block_id, number, effective_day, name, approved_at_ms)
                VALUES ('x', '00000000-0000-0000-0000-0000000000B3', 1, 4, 'Block', 1);
                INSERT INTO training_block_end (block_id, last_day, ended_at_ms)
                VALUES ('00000000-0000-0000-0000-0000000000B3', 10, 1);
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

    private enum OlderStore: String, CaseIterable {
        case v10
        /// At `v9` without `v6`, as build 11 left it.
        case build11
        /// At `v12`, with a training block and a changed workout.
        case build13
    }

    /// A store whose migrations stopped early, with the rows of the phone's store. The triggers are away while
    /// the rows are copied.
    private func olderStore(_ older: OlderStore) throws -> URL {
        let url = dir.url.appendingPathComponent("older \(UUID().uuidString).sqlite")
        let queue = try DatabaseQueue(path: url.path)
        switch older {
        case .v10: try AppDatabase.migrator.migrate(queue, upTo: "v10-session-effort")
        case .build11:
            try AppDatabase.migrator.migrate(queue, upTo: "v5-watch-health-workout")
            try upgradeToBuild11(queue)
        case .build13: try AppDatabase.migrator.migrate(queue, upTo: "v12-workout-changes")
        }
        let source = try phone.files.currentPath()
        try queue.writeWithoutTransaction { db -> Void in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> 'grdb_migrations'
                """)
            let triggers = try Row.fetchAll(db, sql: "SELECT name, sql FROM sqlite_master WHERE type = 'trigger'")
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ATTACH DATABASE ? AS source", arguments: [source])
            try db.inTransaction {
                for trigger in triggers {
                    let name: String = trigger["name"]
                    try db.execute(sql: "DROP TRIGGER main.\"\(name)\"")
                }
                for table in tables {
                    let names = try Row.fetchAll(db, sql: "PRAGMA main.table_info(\"\(table)\")")
                        .map { column -> String in column["name"] }
                    let columns = names.map { name -> String in "\"\(name)\"" }.joined(separator: ", ")
                    // Build 11 knew no operation with figures.
                    let rows = older == .build11 && table == "operation_inbox" ? "WHERE kind <> 'sessionFigures'" : ""
                    try db.execute(sql: """
                        DELETE FROM main."\(table)";
                        INSERT INTO main."\(table)" (\(columns)) SELECT \(columns) FROM source."\(table)" \(rows) ORDER BY rowid;
                        """)
                }
                for trigger in triggers {
                    let sql: String = trigger["sql"]
                    try db.execute(sql: sql)
                }
                return .commit
            }
            try db.execute(sql: "DETACH DATABASE source")
        }
        try queue.close()
        return url
    }

    /// A backup of an older build is upgraded on its way in, with everything it holds.
    func testABackupOfAnOlderSchemaIsUpgraded() throws {
        let all = Set(AppDatabase.migrator.migrations)
        for older in OlderStore.allCases {
            let name = older.rawValue
            if older == .build13 {
                try phone.store.approve(BlockSample.draft(BlockSample.plan([1: [BlockSample.easy()], 4: [BlockSample.bjj()]])))
                try phone.store.approve(
                    BlockSample.change(try phone.store.onlyBlock(), from: 3) { plan in plan.name = "Changed" }, day: 2)
                try swapInOpenWorkout(watch, history.openID)
                try syncOperations(watch, phone.store)
            }
            let file = try sealed(try olderStore(older))
            let manifest = try BackupEnvelope.open(file, code: phone.code, cipher: phone.cipher).0
            let there = Set(manifest.migrations)
            XCTAssertFalse(there.contains("v13-recovery"), name)
            XCTAssertEqual(there.contains("v6-session-figures"), older != .build11, name)
            XCTAssertEqual(there.contains("v10-session-effort"), older != .build11, name)
            XCTAssertEqual(there.contains("v12-workout-changes"), older == .build13, name)
            XCTAssertEqual(manifest.counts["workout_change"], older == .build13 ? 1 : nil, name)
            XCTAssertEqual(manifest.counts["training_block_version"], older == .build13 ? 2 : nil, name)
            XCTAssertNil(manifest.counts["replaced_phone_epoch"], name)
            XCTAssertGreaterThan(manifest.counts["set_attempt"] ?? 0, 0, name)

            let other = try BackupPhone(dir.url.appendingPathComponent("other \(name)"))
            try other.restore(file, of: phone)
            XCTAssertEqual(Set(try other.store.launchSummary().appliedMigrations), all, name)
            for id in [history.finishedID, history.openID] {
                XCTAssertEqual(try other.store.summary(workoutID: id), try phone.store.summary(workoutID: id), name)
            }
            XCTAssertEqual(try other.store.planLibrary().workouts, try phone.store.planLibrary().workouts, name)
            XCTAssertEqual(try other.store.bjjSessions(), try phone.store.bjjSessions(), name)
            XCTAssertEqual(try other.store.allBlocks(), try phone.store.allBlocks(), name)
            XCTAssertNil(try other.store.plannedRunsAreOn(), name)
            let epochs = try XCTUnwrap(try other.store.phoneHoldings()).replacedEpochs
            XCTAssertTrue(epochs.contains(phone.store.identity.databaseEpoch), name)
            XCTAssertNoThrow(try other.backup(), name)
        }
    }

    /// Build 11's order of the migrations gives the same guards, word by word, also through build 13.
    func testAStoreUpgradedThroughBuild11PassesTheCheckOfItsGuards() throws {
        for isThroughBuild13 in [false, true] {
            let queue = try DatabaseQueue(path: dir.path("build 11 \(isThroughBuild13)"))
            try AppDatabase.migrator.migrate(queue, upTo: "v5-watch-health-workout")
            try upgradeToBuild11(queue)
            if isThroughBuild13 { try AppDatabase.migrator.migrate(queue, upTo: "v12-workout-changes") }
            try AppDatabase.migrator.migrate(queue)
            XCTAssertNoThrow(try queue.read { db -> Void in try AppDatabase.requireGuards(db) })
        }
    }

    /// A real guard with other words, or the same ones in another place, which makes it another rule.
    private func changedGuard(_ file: Data, _ changes: [(String, String)]) throws -> String {
        let name = "operation_outbox_settled_is_final"
        let real = try inside(file).queue.read { db -> String in
            try XCTUnwrap(try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = ?", arguments: [name]))
        }
        var changed = real
        for (old, new) in changes {
            XCTAssertTrue(changed.contains(old), old)
            changed = changed.replacingOccurrences(of: old, with: new)
        }
        return "DROP TRIGGER \(name); \(changed);"
    }

    func testOnlySpacingCommentsAndTheQuotesOfATableNameAreLeftOutOfADefinition() {
        func words(_ sql: String) -> [String] {
            AppDatabase.words(sql, unquoting: ["workout"]).map { word -> String in String(decoding: word, as: UTF8.self) }
        }
        let plain = words("CREATE TABLE workout (id TEXT, name TEXT DEFAULT 'a')")
        XCTAssertEqual(plain, ["CREATE", "TABLE", "workout", "(", "id", "TEXT", ",", "name", "TEXT", "DEFAULT", "'a'", ")"])
        XCTAssertEqual(words("CREATE TABLE \"workout\"(id TEXT, -- the 'id'\n  name TEXT DEFAULT 'a' )"), plain)
        XCTAssertEqual(words("x = 'it''s -- (a, \"workout\")  b'"), ["x", "=", "'it''s -- (a, \"workout\")  b'"])
        for (one, other) in [
            ("'deferred'", "'defer\"red'"), ("'a b'", "'a  b'"), ("'workout'", "\"workout\""), ("\"id\"", "id"),
            ("'a''b'", "'a' 'b'"), ("'a' -- b", "'a -- b'"),
        ] {
            XCTAssertNotEqual(words(one), words(other), one)
        }
        // SQLite goes on with a comment until a line feed, whatever else looks like the end of a line.
        for end in ["\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}"] {
            XCTAssertEqual(words("a -- b\(end) CHECK (c)\n d"), ["a", "d"])
        }
        XCTAssertEqual(words("a -- b\r\n d"), ["a", "d"])
        XCTAssertEqual(words("a -- b"), ["a"])
        // One character for a reader, not for SQLite.
        XCTAssertNotEqual(
            AppDatabase.words("'\u{E9}'", unquoting: []), AppDatabase.words("'e\u{301}'", unquoting: []))
    }

    /// A table nobody judged could hold values from Health. It is found before the copy is even cleaned.
    func testAStoreWithATableThatIsNotListedGivesNoBackup() throws {
        try phone.store.rawWrite("CREATE TABLE later (value REAL)")
        let found = problem { _ = try phone.backup() }
        XCTAssertEqual(found, .damaged)
        XCTAssertEqual(phone.hook.steps, [.backupCopied])
        XCTAssertFalse(phone.paths.contains { path -> Bool in path.hasPrefix("work/") })
        try phone.store.rawWrite("DROP TABLE later")
        XCTAssertNoThrow(try phone.backup())
    }

    /// One limit: what can be saved can be opened.
    func testAFileOverTheLimitIsNeitherOfferedNorOpened() throws {
        let file = try phone.backup()
        XCTAssertEqual(phone.files.largestFile, BackupFile.largest)
        XCTAssertEqual(StoreFiles(folder: phone.folder).largestFile, BackupFile.largest)
        let half = StoreFiles(folder: phone.folder, largestFile: file.count / 2, atStep: { _ in })
        let made = problem {
            _ = try half.makeBackup(of: phone.store, code: phone.code, cipher: phone.cipher, app: "1.0 (1)", nowMs: 5_000)
        }
        XCTAssertEqual(made, .tooLarge)
        // The toy's tag is 16 bytes. The real cipher adds 28, which is counted before sealing: 12 more than here.
        let enough = file.count + 40
        let sizes: [(name: String, limit: Int, extra: Int, calls: [String], problem: BackupProblem?)] = [
            (name: "seen before it is read", limit: file.count / 2, extra: 0, calls: [], problem: .tooLarge),
            (name: "seen before it is sealed", limit: file.count, extra: 0, calls: ["hash"], problem: .tooLarge),
            (name: "seen at the end", limit: enough, extra: 80, calls: ["hash", "seal", "hash"], problem: .tooLarge),
            (name: "fits", limit: enough, extra: 0, calls: ["hash", "seal", "hash"], problem: nil),
        ]
        for size in sizes {
            let cipher = CountingCipher(extra: size.extra)
            let files = StoreFiles(folder: phone.folder, largestFile: size.limit, atStep: { _ in })
            let found = problem {
                _ = try files.makeBackup(of: phone.store, code: phone.code, cipher: cipher, app: "1.0 (1)", nowMs: 5_000)
            }
            XCTAssertEqual(found, size.problem, size.name)
            XCTAssertEqual(cipher.calls, size.calls, size.name)
        }
        for (limit, expected) in [(file.count - 1, BackupProblem.tooLarge), (file.count, nil)] as [(Int, BackupProblem?)] {
            let files = StoreFiles(folder: phone.folder, largestFile: limit, atStep: { _ in })
            let opened = problem {
                files.discard(
                    try files.prepareRestore(file, code: phone.code, cipher: phone.cipher, replacing: phone.store))
            }
            XCTAssertEqual(opened, expected)
        }
        XCTAssertFalse(phone.paths.contains { path -> Bool in path.hasPrefix("work/") })
    }

    // MARK: Failures and sudden stops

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
            // A failed switch leaves the prepared copy to nobody: it goes too. Only the list can be new, and
            // it names the store that was in use.
            XCTAssertEqual(phone.paths.filter { path -> Bool in path != "current.json" }, paths, step.rawValue)
            let list = StoreFiles.Record(current: StoreFiles.originalName, kept: [])
            XCTAssertEqual(try phone.files.record(), list, step.rawValue)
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

        for step in BackupStep.allCases where step != .settling {
            let isSwitched = step == .switchMade || step == .switched
            // Just before the switch nobody can tell that it was not made: the new store stays too.
            let isKept = isSwitched || step == .installReady
            let files = StoreFiles(folder: stops.appendingPathComponent(step.rawValue))
            let store = try BackupPhone.launch(files)
            XCTAssertEqual(try dumpAll(store), isSwitched ? after : before, step.rawValue)
            XCTAssertEqual(try files.keptStores().count, isKept ? 1 : 0, step.rawValue)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.unsettledURL.path), step.rawValue)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.workURL.path), step.rawValue)
            let names = try FileManager.default.contentsOfDirectory(atPath: files.folder.path)
            XCTAssertEqual(names.filter { name -> Bool in name.hasPrefix("store-") }.count, isKept ? 1 : 0, step.rawValue)
            // And once more.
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
        let prepared = try phone.prepare(file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.candidate.path))
        XCTAssertFalse(prepared.isListDamaged)
        XCTAssertFalse(phone.paths.contains { path -> Bool in path.contains("trial") })
        phone.files.discard(prepared)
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
            XCTAssertThrowsError(try phone.files.pathAtLaunch())
            XCTAssertEqual(storePaths, paths)
        }
        try FileManager.default.removeItem(at: record)
        XCTAssertThrowsError(try phone.files.pathAtLaunch())
        XCTAssertEqual(storePaths, paths.filter { path -> Bool in path != "current.json" })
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
