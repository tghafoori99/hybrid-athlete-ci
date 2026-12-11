import Foundation
import GRDB
import XCTest
@testable import TrainingStore

/// UI2-5 (D-V2-01): the typical efforts as the phone stores them, the migration `v17-typical-effort`, and backup and
/// restore (UIS-T1, UIS-T3, UIS-T4). Synthetic stores only.
final class TypicalEffortStoreTests: XCTestCase {
    private var folder: PlanFolder!

    override func setUpWithError() throws { folder = try PlanFolder() }
    override func tearDownWithError() throws { folder = nil }

    /// Every one changed from its default.
    private let changed = TypicalEffort(gym: 8, easyRun: 2, longRun: 5, bjjClass: 3, bjjSparring: 9)

    private func schema(_ queue: any StoreAccess) throws -> [String] {
        try queue.read { db -> [String] in
            try String.fetchAll(db, sql: """
                SELECT type || ' ' || name || ' ' || COALESCE(sql, '') FROM sqlite_master ORDER BY type, name
                """)
        }
    }

    private func rows(_ store: AppDatabase) throws -> [DumpRow] {
        try store.dbQueue.read { db -> [DumpRow] in try DumpRow.fetchAll(db, "SELECT * FROM typical_effort") }
    }

    // MARK: UIS-T1, the defaults and the range

    func testWithNoneStoredTheEffortsAreTheDefaultsOfDV201() throws {
        let phone = try folder.open("phone", .phone)
        XCTAssertEqual(try phone.typicalEffort(), .defaults)
        XCTAssertEqual(try phone.typicalEffort(), TypicalEffort(gym: 6, easyRun: 3, longRun: 4, bjjClass: 4, bjjSparring: 7))
        XCTAssertEqual(try rows(phone), [], "nothing is stored for the defaults")
        XCTAssertEqual(try phone.readBlocks().efforts, .defaults, "the block read carries them")
    }

    func testEffortsAreStoredInOneWriteKeptAcrossALaunchAndResetToTheDefaults() throws {
        let phone = try folder.open("phone", .phone)
        try phone.setTypicalEffort(changed, nowMs: 100)
        XCTAssertEqual(try phone.typicalEffort(), changed)
        XCTAssertEqual(try folder.open("phone", .phone).typicalEffort(), changed, "kept across a launch")

        var again = changed
        again.bjjSparring = 10
        try phone.setTypicalEffort(again, nowMs: 200)
        XCTAssertEqual(try phone.typicalEffort(), again, "a second change replaces the first")
        XCTAssertEqual(try rows(phone).count, 1)

        try phone.resetTypicalEffort()
        XCTAssertEqual(try phone.typicalEffort(), .defaults)
        XCTAssertEqual(try rows(phone), [])
        XCTAssertNoThrow(try phone.resetTypicalEffort(), "a second reset changes nothing")
    }

    func testAnEffortOutside1To10IsRefusedAndNothingIsWritten() throws {
        let phone = try folder.open("phone", .phone)
        try phone.setTypicalEffort(changed, nowMs: 100)
        let stored = try rows(phone)
        let outside: [TypicalEffort] = [
            TypicalEffort(gym: 0), TypicalEffort(gym: 11), TypicalEffort(easyRun: 0), TypicalEffort(longRun: 11),
            TypicalEffort(bjjClass: 0), TypicalEffort(bjjSparring: 11), TypicalEffort(bjjSparring: -1),
        ]
        for efforts in outside {
            XCTAssertFalse(efforts.isValid, "\(efforts)")
            XCTAssertEqual(refusal { try phone.setTypicalEffort(efforts, nowMs: 300) }, "a typical effort is out of range")
            XCTAssertEqual(try rows(phone), stored, "nothing written for \(efforts)")
        }
        let edges: [TypicalEffort] = [
            TypicalEffort(gym: 1, easyRun: 1, longRun: 1, bjjClass: 1, bjjSparring: 1),
            TypicalEffort(gym: 10, easyRun: 10, longRun: 10, bjjClass: 10, bjjSparring: 10),
        ]
        for efforts in edges {
            XCTAssertTrue(efforts.isValid)
            try phone.setTypicalEffort(efforts, nowMs: 400)
            XCTAssertEqual(try phone.typicalEffort(), efforts, "1 and 10 are allowed")
        }
        for column in ["gym", "easy_run", "long_run", "bjj_class", "bjj_sparring"] {
            for value in [0, 11] {
                XCTAssertThrowsError(
                    try phone.rawWrite("UPDATE typical_effort SET \(column) = \(value) WHERE id = 1"),
                    "the schema refuses \(column) = \(value) too")
            }
        }
        XCTAssertThrowsError(try phone.rawWrite("""
            INSERT INTO typical_effort (id, gym, easy_run, long_run, bjj_class, bjj_sparring, updated_at_ms)
            VALUES (2, 6, 3, 4, 4, 7, 0)
            """), "one row only")
    }

    func testAFailedWriteStoresNothing() throws {
        let fault = FaultSwitch(on: false)
        let phone = try folder.failing("phone", .phone, command: "setTypicalEffort", fault: fault)
        try phone.setTypicalEffort(changed, nowMs: 100)
        fault.set(true)
        XCTAssertThrowsError(try phone.setTypicalEffort(.defaults, nowMs: 200))
        XCTAssertEqual(try phone.typicalEffort(), changed)
        let reset = FaultSwitch(on: true)
        let other = try folder.failing("other", .phone, command: "resetTypicalEffort", fault: reset)
        try other.setTypicalEffort(changed, nowMs: 100)
        XCTAssertThrowsError(try other.resetTypicalEffort())
        XCTAssertEqual(try other.typicalEffort(), changed)
    }

    func testOnlyThePhoneStoresThem() throws {
        let watch = try folder.open("watch", .watch)
        XCTAssertThrowsError(try watch.setTypicalEffort(changed, nowMs: 100))
        XCTAssertThrowsError(try watch.resetTypicalEffort())
        XCTAssertEqual(try watch.typicalEffort(), .defaults)
    }

    // MARK: UI2-5 fix round 1 (finding 3): one kind at a time, merged in the transaction

    /// Two taps made from the same read of the screen: each writes only its own kind, so both are kept.
    func testTwoEditsFromTheSameReadBothSurvive() throws {
        let phone = try folder.open("phone", .phone)
        let read = try phone.typicalEffort()
        XCTAssertEqual(read, .defaults)
        try phone.setTypicalEffort(.gym, 8, nowMs: 100)
        try phone.setTypicalEffort(.easyRun, 2, nowMs: 200)
        XCTAssertEqual(try phone.typicalEffort(), TypicalEffort(gym: 8, easyRun: 2, longRun: 4, bjjClass: 4, bjjSparring: 7))

        // Also over a stored row: every other kind stays as stored.
        try phone.setTypicalEffort(changed, nowMs: 300)
        try phone.setTypicalEffort(.longRun, 6, nowMs: 400)
        try phone.setTypicalEffort(.bjjSparring, 10, nowMs: 500)
        XCTAssertEqual(try phone.typicalEffort(), TypicalEffort(gym: 8, easyRun: 2, longRun: 6, bjjClass: 3, bjjSparring: 10))
        try phone.setTypicalEffort(.bjjClass, 1, nowMs: 600)
        XCTAssertEqual(try phone.typicalEffort(), TypicalEffort(gym: 8, easyRun: 2, longRun: 6, bjjClass: 1, bjjSparring: 10))
        XCTAssertEqual(try rows(phone).count, 1)
    }

    /// UI2-5 fix round 2 (new 4): a tap on the value that is stored writes nothing, as read in the transaction.
    func testATapOnTheStoredValueWritesNothing() throws {
        let phone = try folder.open("phone", .phone)
        try phone.setTypicalEffort(.gym, 6, nowMs: 100)
        XCTAssertEqual(try rows(phone), [], "the default is not stored")
        try phone.setTypicalEffort(.gym, 8, nowMs: 200)
        let stored = try rows(phone)
        try phone.setTypicalEffort(.gym, 8, nowMs: 300)
        XCTAssertEqual(try rows(phone), stored, "nothing written, not even the time")
        try phone.setTypicalEffort(.gym, 6, nowMs: 400)
        XCTAssertEqual(try phone.typicalEffort().gym, Int64(6), "back to what an older screen showed")
        XCTAssertNotEqual(try rows(phone), stored)
    }

    func testOneKindOutside1To10IsRefusedAndNothingIsWritten() throws {
        let phone = try folder.open("phone", .phone)
        try phone.setTypicalEffort(changed, nowMs: 100)
        let stored = try rows(phone)
        let outside: [(PlannedPart.Kind, Int64)] = [(.gym, 0), (.easyRun, 11), (.longRun, -1), (.bjjClass, 0), (.bjjSparring, 11)]
        for (kind, value) in outside {
            XCTAssertEqual(
                refusal { try phone.setTypicalEffort(kind, value, nowMs: 200) }, "a typical effort is out of range")
            XCTAssertEqual(try rows(phone), stored, "nothing written for \(kind) = \(value)")
        }
        XCTAssertThrowsError(try folder.open("watch", .watch).setTypicalEffort(.gym, 8, nowMs: 300), "the phone only")
    }

    func testAFailedEditOfOneKindStoresNothing() throws {
        let fault = FaultSwitch(on: false)
        let phone = try folder.failing("phone", .phone, command: "setTypicalEffort", fault: fault)
        try phone.setTypicalEffort(.gym, 8, nowMs: 100)
        fault.set(true)
        XCTAssertThrowsError(try phone.setTypicalEffort(.easyRun, 2, nowMs: 200))
        XCTAssertEqual(try phone.typicalEffort(), TypicalEffort(gym: 8))
    }

    func testTheBlockReadCarriesTheStoredEffortsWithAndWithoutABlock() throws {
        let phone = try folder.open("phone", .phone)
        try phone.setTypicalEffort(changed, nowMs: 100)
        XCTAssertNil(try phone.readBlocks().block)
        XCTAssertEqual(try phone.readBlocks().efforts, changed)
        try phone.approve(BlockSample.draft(BlockSample.plan([1: [BlockSample.bjj()]])))
        XCTAssertNotNil(try phone.readBlocks().block)
        XCTAssertEqual(try phone.readBlocks().efforts, changed)
    }

    // MARK: UIS-T3, backup and restore

    func testABackupKeepsTheEffortsAndARestoreBringsThemBack() throws {
        let phone = try BackupPhone(folder.url.appendingPathComponent("phone"))
        try phone.store.setTypicalEffort(changed, nowMs: 100)
        let file = try phone.backup()
        let manifest = try BackupEnvelope.open(file, code: phone.code, cipher: phone.cipher).0
        XCTAssertEqual(manifest.counts["typical_effort"], 1)
        XCTAssertEqual(manifest.migrations.last, "v17-typical-effort")

        try phone.store.resetTypicalEffort()
        try phone.restore(file)
        XCTAssertEqual(try phone.store.typicalEffort(), changed, "the backup's efforts")
        XCTAssertEqual(try phone.store.readBlocks().efforts, changed)

        // The defaults are a backup's too: no row stays no row.
        try phone.store.resetTypicalEffort()
        let defaults = try phone.backup()
        try phone.store.setTypicalEffort(changed, nowMs: 300)
        try phone.restore(defaults)
        XCTAssertEqual(try phone.store.typicalEffort(), .defaults)

        // On another phone.
        let other = try BackupPhone(folder.url.appendingPathComponent("other"))
        try other.restore(file, of: phone)
        XCTAssertEqual(try other.store.typicalEffort(), changed)
    }

    /// `file`'s database as a build before this migration would have made it: no `typical_effort` and no `v17`.
    private func beforeV17(_ file: Data, of phone: BackupPhone) throws -> Data {
        let (manifest, database) = try BackupEnvelope.open(file, code: phone.code, cipher: phone.cipher)
        let url = folder.url.appendingPathComponent("before v17 \(UUID().uuidString).sqlite")
        try database.write(to: url)
        let queue = try DatabaseQueue(path: url.path)
        try queue.writeWithoutTransaction { db -> Void in
            try db.execute(sql: """
                DROP TABLE typical_effort;
                DELETE FROM grdb_migrations WHERE identifier = 'v17-typical-effort';
                """)
        }
        let migrations = try queue.read { db -> [String] in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        let counts = try queue.read { db -> [String: Int64] in try AppDatabase.rowCounts(db) }
        try queue.close()
        let older = try Data(contentsOf: url)
        let fitting = BackupManifest(
            format: manifest.format, app: manifest.app, migrations: migrations, createdAtMs: manifest.createdAtMs,
            counts: counts, databaseBytes: older.count, databaseHash: phone.cipher.hash(older))
        return try BackupEnvelope.seal(fitting, older, code: phone.code, cipher: phone.cipher)
    }

    func testABackupFromBeforeTheMigrationRestoresToTheDefaults() throws {
        let phone = try BackupPhone(folder.url.appendingPathComponent("phone"))
        let watch = try folder.open("watch", .watch)
        _ = try fillPhone(phone.store, watch)
        try phone.store.setTypicalEffort(changed, nowMs: 100)
        let bjj = try phone.store.bjjSessions()
        let workouts = try phone.store.planLibrary().workouts
        let file = try beforeV17(try phone.backup(), of: phone)
        let manifest = try BackupEnvelope.open(file, code: phone.code, cipher: phone.cipher).0
        XCTAssertFalse(manifest.migrations.contains("v17-typical-effort"))
        XCTAssertNil(manifest.counts["typical_effort"])
        XCTAssertEqual(manifest.migrations.last, "v16-block-review")

        try phone.restore(file)
        XCTAssertEqual(try phone.store.typicalEffort(), .defaults)
        XCTAssertEqual(try phone.store.readBlocks().efforts, .defaults)
        XCTAssertEqual(try phone.store.launchSummary().appliedMigrations.last, "v17-typical-effort")
        XCTAssertEqual(try phone.store.bjjSessions(), bjj, "the rest came back")
        XCTAssertEqual(try phone.store.planLibrary().workouts, workouts)
        try phone.store.setTypicalEffort(changed, nowMs: 200)
        XCTAssertEqual(try phone.store.typicalEffort(), changed, "and the restored store takes new ones")
        XCTAssertNoThrow(try phone.backup())
    }

    // MARK: UIS-T4, the migration

    func testTheV17MigrationKeepsEveryRowOfAFilledPhoneAndWatch() throws {
        let phone = try folder.open("phone", .phone)
        let watch = try folder.open("watch", .watch)
        _ = try fillPhone(phone, watch)
        try phone.approve(BlockSample.draft(BlockSample.plan([1: [BlockSample.bjj()], 3: [BlockSample.easy()]])))
        try phone.turnPlannedRuns(on: true)
        let v16 = try DatabaseQueue(path: folder.path("v16"))
        try AppDatabase.migrator.migrate(v16, upTo: "v16-block-review")
        let filled = [
            "phone": ["workout", "set_attempt", "health_run", "bjj_session", "session_effort", "training_block_session",
                      "planned_run_setting"],
            "watch": ["received_plan", "operation_outbox", "set_attempt"],
        ]
        for (name, store, role) in [("phone", phone, DeviceRole.phone), ("watch", watch, DeviceRole.watch)] {
            // Back to v16, which the schema confirms.
            try store.rawWrite("DROP TABLE typical_effort")
            try store.rawWrite("DELETE FROM grdb_migrations WHERE identifier = 'v17-typical-effort'")
            XCTAssertEqual(try schema(store.dbQueue), try schema(v16), name)
            let before = try dumpAll(store)
            for table in filled[name] ?? [] { XCTAssertNotEqual(before[table]?.count ?? 0, 0, "\(name) \(table)") }
            store.closeForGood()

            let upgraded = try folder.open(name, role)
            XCTAssertEqual(try lastMigrations(upgraded.dbQueue, 1), ["v17-typical-effort"], name)
            var after = try dumpAll(upgraded)
            XCTAssertEqual(after.removeValue(forKey: "typical_effort"), [], name)
            XCTAssertEqual(after, before, "every row of \(name)")
            XCTAssertEqual(try upgraded.typicalEffort(), .defaults, name)
            XCTAssertEqual(try upgraded.rawCount("SELECT COUNT(*) FROM pragma_foreign_key_check"), 0, name)
            XCTAssertNoThrow(try upgraded.dbQueue.read { db -> Void in try AppDatabase.requireGuards(db) }, name)
        }
        let upgraded = try folder.open("phone", .phone)
        try upgraded.setTypicalEffort(changed, nowMs: 100)
        XCTAssertEqual(try upgraded.typicalEffort(), changed)
    }

    /// Whatever else a later build registers can run before or after it: v17 refers to no other table.
    func testV17CanRunRightAfterV1() throws {
        let queue = try DatabaseQueue(path: folder.path("early"))
        try AppDatabase.migrator.migrate(queue, upTo: "v1-installation-launch-probe")
        var alone = DatabaseMigrator()
        alone.registerMigration("v17-typical-effort") { db in try AppDatabase.createTypicalEffortSchema(db) }
        try alone.migrate(queue)
        try queue.close()
        let early = try folder.open("early", .phone)
        XCTAssertEqual(try schema(early.dbQueue), try schema(try folder.open("new", .phone).dbQueue))
        XCTAssertNoThrow(try early.dbQueue.read { db -> Void in try AppDatabase.requireGuards(db) })
        try early.setTypicalEffort(changed, nowMs: 100)
        XCTAssertEqual(try early.typicalEffort(), changed)
    }
}
