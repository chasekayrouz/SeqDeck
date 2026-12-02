import Foundation
import CSQLite

enum SQLValue {
    case text(String), integer(Int), blob(Data), null
}

/// Connection is private to Repository's actor. All user values use bound parameters.
final class SQLite {
    private var db: OpaquePointer?
    /// Only repository and snapshot can create a database. The unopened handle has
    /// no pager activity; the gate has exclusive locking before its first access.
    enum Mode { case repository, snapshot, readOnly, gate, unopened, session }
    init(path: String, mode: Mode = .repository, expectedIdentity: FileIdentity? = nil) throws {
        let access = mode == .readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        let flags = mode == .repository || mode == .snapshot ? access | SQLITE_OPEN_CREATE : access
        let code = sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI, nil)
        guard code == SQLITE_OK else {
            let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open database"
            sqlite3_close(db)
            db = nil
            throw SeqDeckError.message(detail)
        }
        // Refuse a replacement before any pragma can read pages or create its sidecars.
        if let expectedIdentity, try fileIdentity() != expectedIdentity { throw LibraryOpenError.libraryChanged }
        if mode == .unopened { return }
        sqlite3_busy_timeout(db, mode == .gate ? 1000 : 5000)
        if mode == .gate {
            guard seqdeck_no_checkpoint_on_close(db) == SQLITE_OK else { throw error() }
            try execute("PRAGMA locking_mode = EXCLUSIVE")
        }
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA trusted_schema = OFF")
        if mode != .readOnly {
            if mode == .repository { try execute("PRAGMA journal_mode = WAL") }
            try execute("PRAGMA synchronous = FULL")
        }
    }
    deinit { close() }
    func close() {
        if let db { sqlite3_close(db); self.db = nil }
    }

    /// A first read proves exclusion in WAL. In rollback mode a read can hold
    /// only a shared lock. Take the write lock too; exclusive locking_mode retains
    /// it after rollback so the same connection can back up, validate and migrate.
    static func exclusiveGate(at url: URL) throws -> SQLite {
        let gate = try SQLite(path: url.path, mode: .gate)
        try gate.execute("BEGIN EXCLUSIVE")
        try gate.execute("ROLLBACK")
        return gate
    }

    private func error() -> Error {
        if sqlite3_errcode(db) & 0xff == SQLITE_BUSY { return LibraryOpenError.inUse }
        return SeqDeckError.message("Repository: \(String(cString: sqlite3_errmsg(db)))")
    }

    struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t

        static func entry(at path: String) throws -> Self {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw LibraryOpenError.libraryChanged }
            return Self(device: info.st_dev, inode: info.st_ino)
        }
    }

    /// Use SQLite's resolved main filename. HAS_MOVED checks that the VFS still
    /// holds the inode at that name. stat does not open or close another descriptor.
    func fileIdentity() throws -> FileIdentity {
        var info = stat(), moved: Int32 = 0
        guard let path = sqlite3_db_filename(db, "main"), stat(path, &info) == 0,
              sqlite3_file_control(db, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK, moved == 0 else {
            throw LibraryOpenError.libraryChanged
        }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    func startWALSession() throws {
        try execute("PRAGMA journal_mode = WAL")
        // The linked SQLite creates its sidecars on the first read after the switch.
        _ = try query("SELECT count(*) FROM sqlite_master")
    }

    func hasWALHeader() throws -> Bool {
        var wal: Int32 = 0
        guard seqdeck_wal_header(db, &wal) == SQLITE_OK else { throw error() }
        return wal != 0
    }

    /// A checkpointed WAL-mode main file can lack its -wal. An ordinary read of it
    /// creates sidecars. Read it as immutable ONLY while the main file is exclusively
    /// locked and both the WAL and rollback journal are absent under that lock.
    static func standaloneProbe<T>(at url: URL, read: (SQLite) throws -> T) throws -> T? {
        let owner = try SQLite(path: url.path, mode: .unopened)
        guard let filename = sqlite3_db_filename(owner.db, "main") else { throw owner.error() }
        let target = URL(fileURLWithPath: String(cString: filename))

        func standalone() -> Bool {
            ["-wal", "-journal"].allSatisfy { suffix in
                var info = stat()
                return lstat(target.path + suffix, &info) != 0 && errno == ENOENT
            }
        }
        guard standalone() else { return nil }
        defer { _ = seqdeck_standalone_lock(owner.db, 0) }
        var rc = seqdeck_standalone_lock(owner.db, 1)
        for _ in 0..<20 where rc == SQLITE_BUSY {
            sqlite3_sleep(50)
            rc = seqdeck_standalone_lock(owner.db, 1)
        }
        if rc == SQLITE_BUSY { throw LibraryOpenError.inUse }
        guard rc == SQLITE_OK else { throw SeqDeckError.message("SQLite could not lock the repository: \(String(cString: sqlite3_errstr(rc))).") }
        guard standalone() else { return nil }
        let probe = try SQLite(path: target.absoluteString + "?immutable=1", mode: .readOnly)
        defer { probe.close() }
        return try read(probe)
    }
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
