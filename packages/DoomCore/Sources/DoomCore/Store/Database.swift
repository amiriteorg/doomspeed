import Foundation
import SQLite3

/// The little of SQLite that the app needs. Used from one queue only.
final class Database {
    enum Value { case int(Int64), real(Double), text(String), blob(Data), null }

    struct Failure: LocalizedError {
        let code: Int32, message: String
        var errorDescription: String? { "The history on this phone has a problem: \(message)." }
        var isDamaged: Bool { [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) }
    }

    /// Valid only while it is handed over.
    struct Row {
        fileprivate let statement: OpaquePointer

        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func real(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        func blob(_ column: Int32) -> Data {
            sqlite3_column_blob(statement, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column))) } ?? Data()
        }
    }

    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(path: String) throws {
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        guard code == SQLITE_OK else { defer { sqlite3_close_v2(handle) }; throw failure(code) }
        sqlite3_extended_result_codes(handle, 1)
        sqlite3_busy_timeout(handle, 2000)
        // Readers don't wait for a writer. A crash of the app loses nothing; only a power cut can lose the last moment.
        try execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON")
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(handle)
    }

    private func failure(_ code: Int32) -> Failure { Failure(code: code, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "error \(code)") }

    func execute(_ script: String) throws {
        let code = sqlite3_exec(handle, script, nil, nil, nil)
        guard code == SQLITE_OK else { throw failure(code) }
    }

    /// Runs one statement. Statements are kept, because the same few are used over and over.
    func run(_ sql: String, _ values: [Value] = [], onRow: (Row) throws -> Void = { _ in }) throws {
        let statement: OpaquePointer
        if let known = statements[sql] { statement = known } else {
            var new: OpaquePointer?
            let code = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &new, nil)
            guard code == SQLITE_OK, let new else { throw failure(code) }
            statements[sql] = new
            statement = new
        }
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        // SQLite makes its own copy, because these values are gone after the call.
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let place = Int32(index + 1)
            let code = switch value {
            case .int(let value): sqlite3_bind_int64(statement, place, value)
            case .real(let value): sqlite3_bind_double(statement, place, value)
            case .text(let value): sqlite3_bind_text(statement, place, value, Int32(value.utf8.count), copy)
            case .blob(let value): value.withUnsafeBytes { sqlite3_bind_blob(statement, place, $0.baseAddress, Int32($0.count), copy) }
            case .null: sqlite3_bind_null(statement, place)
            }
            guard code == SQLITE_OK else { throw failure(code) }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try onRow(Row(statement: statement))
            case SQLITE_DONE: return
            case let code: throw failure(code)
            }
        }
    }

    /// Everything or nothing.
    func together(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
