import Foundation

/// A value bound to, or read from, a SQLite statement.
enum SQLValue: Equatable {
    case null
    case integer(Int64)
    case text(String)
}

#if canImport(CSQLite)
import CSQLite

/// A private connection to the memory databases. It is used only under `MemoryStore`'s actor isolation, and it never
/// leaves that store.
final class MemoryDatabase {
    private var handle: OpaquePointer?

    /// `SQLITE_TRANSIENT`: SQLite copies bound text before the call returns.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) throws {
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard code == SQLITE_OK else {
            let error = failure()
            sqlite3_close_v2(handle)
            throw error
        }
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    /// Runs one or more statements that return no rows.
    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    /// Runs one statement that returns no rows, and reports how many rows it changed.
    @discardableResult
    func run(_ sql: String, _ values: [SQLValue] = []) throws -> Int {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
        return Int(sqlite3_changes(handle))
    }

    func rows(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]] {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var result: [[SQLValue]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                result.append(try columns(of: statement))
            case SQLITE_DONE:
                return result
            default:
                throw failure()
            }
        }
    }

    /// Runs `body` inside one immediate transaction. Any throw rolls the whole body back.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try exec("COMMIT")
            return value
        } catch {
            sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func prepare(_ sql: String, _ values: [SQLValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure()
        }
        do {
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                let code: Int32
                switch value {
                case .null:
                    code = sqlite3_bind_null(statement, index)
                case .integer(let number):
                    code = sqlite3_bind_int64(statement, index, number)
                case .text(let string):
                    code = sqlite3_bind_text(statement, index, string, -1, Self.transient)
                }
                guard code == SQLITE_OK else { throw failure() }
            }
        } catch {
            sqlite3_finalize(statement)
            throw error
        }
        return statement
    }

    private func columns(of statement: OpaquePointer) throws -> [SQLValue] {
        var values: [SQLValue] = []
        for index in 0..<sqlite3_column_count(statement) {
            switch sqlite3_column_type(statement, index) {
            case SQLITE_NULL:
                values.append(.null)
            case SQLITE_INTEGER:
                values.append(.integer(sqlite3_column_int64(statement, index)))
            case SQLITE_TEXT:
                values.append(.text(text(statement, index)))
            default:
                // Blobs and reals never appear in the memory schema. Refusing them keeps a foreign value from being
                // read as something it is not.
                throw MemoryError.corrupt("unexpected column type in the memory database")
            }
        }
        return values
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, index) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, index))
        return String(decoding: UnsafeRawBufferPointer(start: pointer, count: count), as: UTF8.self)
    }

    private func failure() -> MemoryError {
        guard let handle, let message = sqlite3_errmsg(handle) else { return .database("unknown error") }
        return .database(String(cString: message))
    }
}
#else
/// Stand-in on platforms without the system SQLite library. Every operation fails closed.
final class MemoryDatabase {
    init(path: String) throws {
        throw MemoryError.unavailable
    }

    func exec(_ sql: String) throws {
        throw MemoryError.unavailable
    }

    @discardableResult
    func run(_ sql: String, _ values: [SQLValue] = []) throws -> Int {
        throw MemoryError.unavailable
    }

    func rows(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]] {
        throw MemoryError.unavailable
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        throw MemoryError.unavailable
    }
}
#endif

extension MemoryDatabase {
    /// The first column of the first row, for queries that return one integer such as `PRAGMA user_version`.
    func integer(_ sql: String, _ values: [SQLValue] = []) throws -> Int64 {
        guard case .integer(let value)? = try rows(sql, values).first?.first else {
            throw MemoryError.corrupt("expected an integer from the memory database")
        }
        return value
    }
}
