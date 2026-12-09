import CSQLite
import Foundation

struct SQLiteFailure: LocalizedError {
    let code: Int32
    let message: String

    var errorDescription: String? { "SQLite (\(code)) · \(message)" }
}

enum SQLiteValue {
    case integer(Int64)
    case text(String)
    case null

    init(_ optional: Int64?) {
        self = optional.map(Self.integer) ?? .null
    }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class SQLiteConnection {
    let handle: OpaquePointer

    init(url: URL, readOnly: Bool = false) throws {
        var database: OpaquePointer?
        let mode = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            | SQLITE_OPEN_NOMUTEX
        let result = sqlite3_open_v2(url.path, &database, mode, nil)
        guard result == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开索引"
            sqlite3_close(database)
            throw SQLiteFailure(code: result, message: message)
        }
        handle = database
        sqlite3_busy_timeout(database, 3_000)
    }

    deinit { sqlite3_close(handle) }

    func execute(_ sql: String) throws {
        let result = sqlite3_exec(handle, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw failure(result) }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw failure(result) }
        return SQLiteStatement(statement, connection: self)
    }

    func run(_ sql: String, _ values: [SQLiteValue] = []) throws {
        let statement = try prepare(sql)
        try statement.bind(values)
        _ = try statement.step()
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    var lastInsertID: Int64 { sqlite3_last_insert_rowid(handle) }
    var changedRows: Int32 { sqlite3_changes(handle) }
    var totalChangedRows: Int64 { sqlite3_total_changes64(handle) }

    func failure(_ code: Int32) -> SQLiteFailure {
        SQLiteFailure(code: code, message: String(cString: sqlite3_errmsg(handle)))
    }

    func withCancellation<T>(_ cancellation: SearchCancellation, body: () throws -> T) throws -> T {
        try cancellation.check()
        let context = Unmanaged.passUnretained(cancellation).toOpaque()
        sqlite3_progress_handler(handle, 2_000, { context in
            guard let context else { return 0 }
            let cancellation = Unmanaged<SearchCancellation>.fromOpaque(context).takeUnretainedValue()
            return cancellation.isCancelled ? 1 : 0
        }, context)
        defer { sqlite3_progress_handler(handle, 0, nil, nil) }

        do {
            return try withExtendedLifetime(cancellation, body)
        } catch let error as SQLiteFailure where error.code == SQLITE_INTERRUPT {
            throw CancellationError()
        }
    }
}

final class SQLiteStatement {
    private let handle: OpaquePointer
    private let connection: SQLiteConnection

    init(_ handle: OpaquePointer, connection: SQLiteConnection) {
        self.handle = handle
        self.connection = connection
    }

    deinit { sqlite3_finalize(handle) }

    func bind(_ values: [SQLiteValue]) throws {
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .integer(let number): result = sqlite3_bind_int64(handle, index, number)
            case .text(let string): result = sqlite3_bind_text(handle, index, string, -1, transient)
            case .null: result = sqlite3_bind_null(handle, index)
            }
            guard result == SQLITE_OK else { throw connection.failure(result) }
        }
    }

    func step() throws -> Bool {
        let result = sqlite3_step(handle)
        if result == SQLITE_ROW { return true }
        if result == SQLITE_DONE { return false }
        throw connection.failure(result)
    }

    func integer(_ index: Int32) -> Int64 { sqlite3_column_int64(handle, index) }
    func isNull(_ index: Int32) -> Bool { sqlite3_column_type(handle, index) == SQLITE_NULL }
    func optionalInteger(_ index: Int32) -> Int64? { isNull(index) ? nil : integer(index) }

    func text(_ index: Int32) -> String {
        guard let value = sqlite3_column_text(handle, index) else { return "" }
        return String(cString: value)
    }
}
