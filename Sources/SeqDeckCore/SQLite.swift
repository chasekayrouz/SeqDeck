import Foundation
import CSQLite

enum SQLValue {
    case text(String), integer(Int), blob(Data), null
}

/// Connection is private to Repository's actor. All user values use bound parameters.
final class SQLite {
    private var db: OpaquePointer?
    /// `readExisting` opens only an existing file and refuses every change to it, but unlike
    /// `readOnly` it can create the WAL sidecars that reading a WAL-mode file needs.
    enum Mode { case repository, snapshot, readOnly, readExisting }
    init(path: String, mode: Mode = .repository) throws {
        let flags = mode == .readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | (mode == .readExisting ? 0 : SQLITE_OPEN_CREATE)
        let code = sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK else {
            let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open database"
            sqlite3_close(db)
            db = nil
            throw SeqDeckError.message(detail)
        }
        sqlite3_busy_timeout(db, 5000)
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA trusted_schema = OFF")
        if mode == .readExisting { try execute("PRAGMA query_only = ON") }
        else if mode != .readOnly {
            if mode == .repository { try execute("PRAGMA journal_mode = WAL") }
            try execute("PRAGMA synchronous = FULL")
        }
    }
    deinit { sqlite3_close(db) }

    /// Reads an existing database without changing it. A read-only connection cannot create
    /// the sidecars of a WAL-mode file whose `-wal` is missing (copied or restored without
    /// it), so SQLite reports SQLITE_CANTOPEN; only then is the file read through `readExisting`.
    static func probe(path: String) throws -> SQLite {
        let connection = try SQLite(path: path, mode: .readOnly)
        do {
            _ = try connection.query("SELECT count(*) FROM sqlite_master")
            return connection
        } catch where sqlite3_errcode(connection.db) & 0xff == SQLITE_CANTOPEN
                        && FileManager.default.fileExists(atPath: path) && !FileManager.default.fileExists(atPath: path + "-wal") {
            return try SQLite(path: path, mode: .readExisting)
        }
    }
    private func error() -> SeqDeckError { .message("Repository: \(String(cString: sqlite3_errmsg(db)))") }
    func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        _ = try query(sql, values)
    }
    func query(_ sql: String, _ values: [SQLValue] = [], cancellable: Bool = false) throws -> [[String: SQLValue]] {
        // Opt in only for read-only analysis. Writes must finish or roll back normally.
        if cancellable {
            try Task.checkCancellation()
            sqlite3_progress_handler(db, 4096, { _ in Task<Never, Never>.isCancelled ? 1 : 0 }, nil)
        }
        defer { if cancellable { sqlite3_progress_handler(db, 0, nil, nil) } }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let code: Int32
            switch value {
            case .text(let text): code = sqlite3_bind_text(statement, position, text, -1, transient)
            case .integer(let number): code = sqlite3_bind_int64(statement, position, Int64(number))
            case .blob(let data): code = data.withUnsafeBytes { sqlite3_bind_blob(statement, position, $0.baseAddress, Int32(data.count), transient) }
            case .null: code = sqlite3_bind_null(statement, position)
            }
            guard code == SQLITE_OK else { throw error() }
        }
        var rows: [[String: SQLValue]] = []
        while true {
            let code = sqlite3_step(statement)
            if cancellable { try Task.checkCancellation() }
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw error() }
            var row: [String: SQLValue] = [:]
            for column in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, column))
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row[name] = .integer(Int(sqlite3_column_int64(statement, column)))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(statement, column)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    row[name] = .blob(count == 0 ? Data() : Data(bytes: sqlite3_column_blob(statement, column)!, count: count))
                default: row[name] = .null
                }
            }
            rows.append(row)
        }
    }
    /// A single SQLite backup step holds a consistent read snapshot and commits
    /// the destination atomically. finish() rolls back an incomplete transfer.
    /// No filesystem copying/replacing of a live database or its WAL is involved.
    func copyContents(to destination: SQLite) throws {
        guard let backup = sqlite3_backup_init(destination.db, "main", db, "main") else {
            throw destination.error()
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else {
            let code = step == SQLITE_DONE ? finish : step
            throw SeqDeckError.message("SQLite snapshot failed: \(String(cString: sqlite3_errstr(code))) (\(code)).")
        }
    }

    /// Read a coherent head/payload across multiple SELECTs, reusing a write
    /// transaction when called by mutation code.
    func readSnapshot<T>(_ body: () throws -> T) throws -> T {
        if sqlite3_get_autocommit(db) == 0 { return try body() }
        try execute("BEGIN DEFERRED")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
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
}

extension Dictionary where Key == String, Value == SQLValue {
    func string(_ key: String) -> String { optionalString(key) ?? "" }
    func optionalString(_ key: String) -> String? {
        if case .text(let text) = self[key] { return text }
        return nil
    }
    func int(_ key: String) -> Int {
        if case .integer(let number) = self[key] { return number }
        return 0
    }
}
