import Foundation
import GRDB
import XCTest
@testable import TrainingStore

enum PlanSample {
    static let press = ExerciseDetails(id: "press", name: "Press")
    static let squat = ExerciseDetails(
        id: "squat", name: "Squat", bodyArea: .legs, equipment: .barbell, loadConvention: .barTotal, loadStepGrams: 2_500)
    static let pull = ExerciseDetails(
        id: "pull", name: "Pull", bodyArea: .back, equipment: .bodyweight, loadConvention: .bodyweightPlus,
        loadStepGrams: 1_250)
}

/// A temporary folder of databases for one test.
final class PlanFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-plan-\(UUID().uuidString)")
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
    func failing(_ name: String, _ role: DeviceRole, command: String, fault: FaultSwitch) throws -> AppDatabase {
        try AppDatabase(path: path(name), role: role, nowMs: 1) { _, operation in
            if operation == command, fault.isOn { throw StoreError.storage("injected failure") }
        }
    }

    /// A phone with the three sample exercises and one workout, "Day 1": press, then squat.
    func phoneWithPlan() throws -> (store: AppDatabase, workout: WorkoutDetails) {
        let phone = try open("phone", .phone)
        for exercise in [PlanSample.press, PlanSample.squat, PlanSample.pull] {
            try phone.saveExercise(exercise, nowMs: 10)
        }
        let workout = WorkoutDetails(name: "Day 1", lines: [WorkoutLine(PlanSample.press), WorkoutLine(PlanSample.squat)])
        try phone.saveWorkout(workout, nowMs: 11)
        return (store: phone, workout: workout)
    }
}

/// Every row of every table, to show that nothing at all changed.
func dumpAll(_ store: AppDatabase) throws -> [String: [DumpRow]] {
    try store.dbQueue.read { db -> [String: [DumpRow]] in
        let tables = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master
            WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name
            """)
        var rows: [String: [DumpRow]] = [:]
        for table in tables {
            rows[table] = try DumpRow.fetchAll(db, "SELECT * FROM \"\(table)\" ORDER BY rowid")
        }
        return rows
    }
}

/// The short reason a command was refused with, or nil when it was not.
func refusal(_ command: () throws -> Void) -> String? {
    do {
        try command()
        return nil
    } catch StoreError.invalid(let reason) {
        return reason
    } catch {
        return "another error: \(error)"
    }
}

func isConflict(_ command: () throws -> Void) -> Bool {
    do {
        try command()
        return false
    } catch StoreError.conflict {
        return true
    } catch {
        return false
    }
}

/// What the phone publishes now.
func phoneState(_ phone: AppDatabase) throws -> PhonePlanState {
    guard case .phone(let state) = try PlanStateWire.decode(try XCTUnwrap(try phone.planState(), "the phone has a plan")) else {
        throw StoreError.invalid("not a phone's state")
    }
    return state
}

/// What the watch publishes now.
func watchState(_ watch: AppDatabase) throws -> WatchPlanState {
    guard case .watch(let state) = try PlanStateWire.decode(try XCTUnwrap(try watch.planState())) else {
        throw StoreError.invalid("not a watch's state")
    }
    return state
}

/// The phone's current plan, as the watch would read it.
func waitingSnapshot(_ phone: AppDatabase) throws -> PlanSnapshot {
    try phoneState(phone).plan
}

/// The watch takes in the phone's state.
func tell(_ watch: AppDatabase, of phone: AppDatabase) throws {
    let state = try phoneState(phone)
    try watch.receivePlan(state.plan, nowMs: 20)
    try watch.hearPhone(state.pairingID)
}

/// Brings the plan to the watch and the watch's state back.
func deliverPlan(_ phone: AppDatabase, _ watch: AppDatabase) throws {
    try tell(watch, of: phone)
    let outcome = try phone.noteWatchState(try watchState(watch))
    XCTAssertNotEqual(outcome, .unconfirmed, "the watch on the wrist")
}

/// What the migrations of the other work items do to a store, whichever side of `v7` they run on:
/// `v6-session-figures` rebuilds both operation tables from their stored definition and adds tables
/// that refer to `workout`; `v8-health-runs` adds tables that refer to nothing.
func applyStandInsForV6AndV8(_ queue: DatabaseQueue) throws {
    try queue.writeWithoutTransaction { db -> Void in
        try db.execute(sql: "PRAGMA foreign_keys = OFF")
        try db.inTransaction {
            for table in ["operation_outbox", "operation_inbox"] {
                let definition = try XCTUnwrap(try String.fetchOne(
                    db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", arguments: [table]))
                let start = try XCTUnwrap(definition.firstIndex(of: "("))
                let widened = String(definition[start...])
                    .replacingOccurrences(of: "'addSet'", with: "'addSet', 'sessionFigures'")
                let dependants = try Row.fetchAll(
                    db, sql: """
                        SELECT type, name, sql FROM sqlite_master
                        WHERE tbl_name = ? AND type IN ('index', 'trigger') AND sql IS NOT NULL ORDER BY rowid
                        """,
                    arguments: [table])
                for item in dependants {
                    let type: String = item["type"]
                    let name: String = item["name"]
                    try db.execute(sql: "DROP \(type) \"\(name)\"")
                }
                try db.execute(sql: "CREATE TABLE \"\(table)_rebuilt\" " + widened)
                try db.execute(sql: "INSERT INTO \"\(table)_rebuilt\" SELECT * FROM \"\(table)\" ORDER BY rowid")
                try db.execute(sql: "DROP TABLE \"\(table)\"")
                try db.execute(sql: "ALTER TABLE \"\(table)_rebuilt\" RENAME TO \"\(table)\"")
                for item in dependants {
                    let sql: String = item["sql"]
                    try db.execute(sql: sql)
                }
            }
            try db.execute(sql: """
                CREATE TABLE session_figures (
                    workout_id TEXT PRIMARY KEY REFERENCES workout(id), duration_seconds INTEGER) STRICT;
                CREATE TABLE start_request (request_id TEXT PRIMARY KEY, workout_id TEXT REFERENCES workout(id)) STRICT;
                CREATE TABLE watch_health_access (id INTEGER PRIMARY KEY CHECK (id = 1), access TEXT NOT NULL) STRICT;
                CREATE TABLE health_run (health_uuid TEXT PRIMARY KEY, started_at_ms INTEGER NOT NULL) STRICT;
                CREATE TABLE health_run_decision (
                    first_uuid TEXT NOT NULL, second_uuid TEXT NOT NULL, PRIMARY KEY (first_uuid, second_uuid)) STRICT;
                CREATE TABLE health_run_import (id INTEGER PRIMARY KEY CHECK (id = 1), anchor BLOB) STRICT;
                INSERT INTO health_run_import (id) VALUES (1);
                """)
            return .commit
        }
        try db.execute(sql: "PRAGMA foreign_keys = ON")
    }
}

/// Delivers every pending operation to the phone, which must apply each one.
func syncOperations(_ watch: AppDatabase, _ phone: AppDatabase) throws {
    for entry in try watch.pendingOperations() {
        let receipt = try phone.ingest(entry.operation, nowMs: 50)
        XCTAssertEqual(receipt.disposition, .applied)
        try watch.acknowledge(receipt, nowMs: 60)
    }
}

/// Starts the workout the watch's Today offers.
func startNext(_ watch: AppDatabase, nowMs: Int64 = 100) throws -> StartedWorkout {
    let next = try XCTUnwrap(try watch.watchPlan()?.next)
    return try watch.startWorkout(token: UUID(), plannedSessionID: next.plannedSessionID, nowMs: nowMs)
}
