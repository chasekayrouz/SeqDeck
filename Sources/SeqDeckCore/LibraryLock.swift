import Darwin
import Foundation
import os

/// A launch owns these flock-style locks until process exit. Never unlink a lock file:
/// a new inode at the same name could be locked independently of the old one.
public enum LibraryLock {
    public static func url(for database: URL) -> URL {
        database.deletingPathExtension().appendingPathExtension("lock")
    }

    public enum Failure: LocalizedError {
        case occupied(version: String?, pid: Int32?)
        case unavailable(String)

        public var errorDescription: String? {
            switch self {
            case let .occupied(version?, pid?):
                "SeqDeck \(version) (process ID \(pid)) has this library open. This launch didn’t change the library itself."
            case .occupied:
                "Another copy of SeqDeck has this library open. This launch didn’t change the library itself."
            case .unavailable(let reason): reason
            }
        }
    }

    fileprivate struct Target: Sendable {
        let path: String
        let identity: SQLite.FileIdentity?

        static func read(_ database: URL) throws -> Target {
            if let path = resolvedPath(database.path) {
                return Target(path: path, identity: try .entry(at: path))
            }
            var entry = stat()
            guard lstat(database.path, &entry) != 0, errno == ENOENT,
                  let parent = resolvedPath(database.deletingLastPathComponent().path) else {
                throw LibraryOpenError.libraryChanged
            }
            return Target(path: (parent as NSString).appendingPathComponent(database.lastPathComponent), identity: nil)
        }
    }

    public struct Held: Sendable {
        fileprivate let files: [String: SQLite.FileIdentity]
        fileprivate let requestedPath: String
        fileprivate let expected: OSAllocatedUnfairLock<Target>

        public func require(for database: URL) throws {
            try require(for: database, opened: nil)
        }

        func require(for database: URL, opened: SQLite.FileIdentity?) throws {
            let target = try Target.read(database)
            guard opened == nil || opened == target.identity else { throw LibraryOpenError.libraryChanged }
            for path in LibraryLock.paths(for: database, target: target) {
                var entry = stat()
                guard lstat(path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG, entry.st_nlink == 1,
                      let resolved = LibraryLock.resolvedPath(path),
                      files[resolved] == SQLite.FileIdentity(device: entry.st_dev, inode: entry.st_ino) else {
                    throw LibraryOpenError.libraryChanged
                }
            }
            try expected.withLock { launch in
                guard launch.path == target.path, launch.identity == nil || launch.identity == target.identity else {
                    throw LibraryOpenError.libraryChanged
                }
                // A new library first acquires its inode when SQLite creates it.
                launch = target
            }
        }

        /// Recovery installs a regular file at the requested name, even when that name was a link.
        /// Keep the prior binding for the case where rollback puts the original back.
        func bindRecoverySnapshot(_ identity: SQLite.FileIdentity) -> () -> Void {
            let previous = expected.withLock { target in
                let original = target
                target = Target(path: requestedPath, identity: identity)
                return original
            }
            return { expected.withLock { $0 = previous } }
        }
    }

    private static func resolvedPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func paths(for database: URL, target: Target) -> [String] {
        Set([url(for: database).path, url(for: URL(fileURLWithPath: target.path)).path]).sorted()
    }

    @discardableResult public static func acquire(for database: URL, version: String) throws -> Held {
        let record = Data("SeqDeck \(getpid()) \(version)\n".utf8)
        let bytes = parseHolder(record) != nil ? record : Data("SeqDeck \(getpid()) development build\n".utf8)
        if database.pathExtension.lowercased() == "lock" {
            throw Failure.unavailable("The repository and its lock file have the same name. Choose another database filename.")
        }
        let parent = database.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var held: [Int32] = []
        var files: [String: SQLite.FileIdentity] = [:]
        do {
            let target = try Target.read(database)
            guard (target.path as NSString).pathExtension.lowercased() != "lock" else {
                throw Failure.unavailable("The repository and its lock file have the same name. Choose another database filename.")
            }
            guard let directory = resolvedPath(parent.path) else { throw LibraryOpenError.libraryChanged }
            let requested = (directory as NSString).appendingPathComponent(database.lastPathComponent)
            for path in paths(for: database, target: target) {
                var entry = stat()
                if lstat(path, &entry) == 0, held.contains(where: { fd in
                    var own = stat()
                    return fstat(fd, &own) == 0 && entry.st_dev == own.st_dev && entry.st_ino == own.st_ino
                }) {
                    guard let resolved = resolvedPath(path) else { throw LibraryOpenError.libraryChanged }
                    files[resolved] = SQLite.FileIdentity(device: entry.st_dev, inode: entry.st_ino)
                    continue
                }
                let fd = open(path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
                guard fd >= 0 else {
                    let code = errno
                    if code == EWOULDBLOCK {
                        let holder = readHolder(path)
                        throw Failure.occupied(version: holder?.version, pid: holder?.pid)
                    }
                    throw Failure.unavailable("SeqDeck could not lock \(path): \(String(cString: strerror(code))).")
                }
                held.append(fd)
                guard fstat(fd, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG, entry.st_nlink == 1 else {
                    throw Failure.unavailable("The library lock at \(path) must be a regular file with one link.")
                }
                guard let resolved = resolvedPath(path) else { throw LibraryOpenError.libraryChanged }
                files[resolved] = SQLite.FileIdentity(device: entry.st_dev, inode: entry.st_ino)
                // Do not overwrite an unrelated file already using this name.
                if entry.st_size > 0 && holder(fd) == nil {
                    throw Failure.unavailable("SeqDeck could not recognize the library lock file at \(path).")
                }
            }
            let lock = Held(files: files, requestedPath: requested, expected: OSAllocatedUnfairLock(initialState: target))
            try lock.require(for: database)
            for fd in held { try writeRecord(bytes, to: fd) }
            // Keep the descriptors open through process exit, including in Recovery Mode.
            return lock
        } catch {
            for fd in held { close(fd) }
            if error as? LibraryOpenError == .libraryChanged {
                throw Failure.unavailable("The library or its lock file changed during launch. Quit SeqDeck and open it again.")
            }
            throw error
        }
    }

    /// Replaces the record in a locked lock file. A launch interrupted between the two calls
    /// leaves an empty file, which the next launch accepts. A failed or partial write is
    /// cleared again, because a later launch refuses a partial record; if clearing fails
    /// too, the error says to empty the file.
    static func writeRecord(_ bytes: Data, to fd: Int32,
                            write: (Int32, UnsafeRawPointer?, Int, off_t) -> Int = pwrite) throws {
        guard ftruncate(fd, 0) == 0 else {
            throw Failure.unavailable("SeqDeck could not write its library lock: \(String(cString: strerror(errno))).")
        }
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count, 0) }
        guard written == bytes.count else {
            let reason = written < 0 ? String(cString: strerror(errno)) : "the record was only partly written"
            guard ftruncate(fd, 0) == 0 else {
                throw Failure.unavailable("SeqDeck could not write its library lock (\(reason)) and could not clear the partial record. Empty the lock file before opening this library again.")
            }
            throw Failure.unavailable("SeqDeck could not write its library lock: \(reason).")
        }
    }

    private static func readHolder(_ path: String) -> (version: String, pid: Int32)? {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return holder(fd)
    }

    private static func holder(_ fd: Int32) -> (version: String, pid: Int32)? {
        var entry = stat()
        guard fstat(fd, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG,
              (1...256).contains(entry.st_size) else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(entry.st_size))
        guard pread(fd, &buffer, buffer.count, 0) == buffer.count else { return nil }
        return parseHolder(Data(buffer))
    }

    private static func parseHolder(_ data: Data) -> (version: String, pid: Int32)? {
        guard data.count <= 256, data.last == 10,
              let record = String(data: data.dropLast(), encoding: .utf8) else { return nil }
        let fields = record.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == "SeqDeck", let pid = Int32(fields[1]), pid > 0,
              String(pid) == fields[1] else { return nil }
        let version = String(fields[2])
        let token = !version.isEmpty && version.utf8.allSatisfy { byte in
            switch byte {
            case 48...57, 65...90, 97...122, 43, 45, 46, 95: true // ASCII letters, digits, + - . _
            default: false
            }
        }
        guard token || version == "development build" else { return nil }
        return (version, pid)
    }
}
