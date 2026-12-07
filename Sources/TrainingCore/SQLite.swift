import Foundation
import CSQLite

enum SQLValue {
    case int(Int64), text(String), null
}
// All access is serial in this harness. Production must use a serial actor/queue.
final class SQLiteConnection {
    private let handle: OpaquePointer
    init(path: String) throws {
        var db: OpaquePointer?
        let code = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw FoundationError.storage("Unable to open SQLite database: \(code)")
        }
        sqlite3_busy_timeout(db, 5000)
        guard sqlite3_exec(db, "PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;", nil, nil, nil) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(db))
            sqlite3_close(db)
            throw FoundationError.storage(message)
        }
        handle = db
    }
    deinit { sqlite3_close(handle) }
    private var error: FoundationError { .storage(String(cString: sqlite3_errmsg(handle))) }
    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error }
    }
    private func statement(_ sql: String, _ values: [SQLValue]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error }
        do {
            guard Int(sqlite3_bind_parameter_count(stmt)) == values.count else {
                throw FoundationError.storage("Wrong SQL binding count")
            }
            for (i, v) in values.enumerated() {
                let n = Int32(i + 1), rc: Int32
                switch v {
                case .int(let x): rc = sqlite3_bind_int64(stmt, n, x)
                case .text(let s): rc = sqlite3_bind_text(stmt, n, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                case .null: rc = sqlite3_bind_null(stmt, n)
                }
                guard rc == SQLITE_OK else { throw error }
            }
            return stmt
        } catch { sqlite3_finalize(stmt); throw error }
    }
    func run(_ sql: String, _ values: [SQLValue] = []) throws {
        let stmt = try statement(sql, values); defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error }
    }
    func rows<T>(_ sql: String, _ values: [SQLValue] = [], _ transform: (OpaquePointer) throws -> T) throws -> [T] {
        let stmt = try statement(sql, values); defer { sqlite3_finalize(stmt) }
        var result = [T]()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: result.append(try transform(stmt))
            case SQLITE_DONE: return result
            default: throw error
            }
        }
    }
    func transaction<T>(_ work: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do { let result = try work(); try exec("COMMIT"); return result }
        catch { try? exec("ROLLBACK"); throw error }
    }
}
func text(_ stmt: OpaquePointer, _ index: Int32) throws -> String {
    guard let ptr = sqlite3_column_text(stmt, index) else { throw FoundationError.storage("Unexpected NULL") }
    return String(cString: ptr)
}
func number(_ stmt: OpaquePointer, _ index: Int32) -> Int64 { sqlite3_column_int64(stmt, index) }
func nullableNumber(_ stmt: OpaquePointer, _ index: Int32) -> Int? {
    sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : Int(number(stmt,index))
}
func sql(_ uuid: UUID) -> SQLValue { .text(uuid.uuidString) }
func sql(_ n: Int) -> SQLValue { .int(Int64(n)) }
func sql(_ n: Int?) -> SQLValue { n.map { .int(Int64($0)) } ?? .null }
func canonicalJSON<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}
func decodeOperation(_ string: String) throws -> SyncOperation {
    try JSONDecoder().decode(SyncOperation.self, from: Data(string.utf8))
}
