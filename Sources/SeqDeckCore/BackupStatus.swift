import Foundation
import CryptoKit

/// A SeqDeck snapshot file, dated by the UTC timestamp in its name, not its modification time.
public struct BackupFile: Equatable, Sendable {
    public let url: URL
    /// "backup", "before-restore" or "pre-migration-vN".
    public let reason: String
    public let date: Date
}

/// The result of checking a backup file. A bad backup is a report, not an error.
public struct BackupVerification: Equatable, Sendable {
    public let url: URL
    public let bytes: Int
    /// Of the file as read; the file itself is never opened by SQLite.
    public let sha256: String
    /// From a SeqDeck backup filename, when it has one.
    public let date: Date?
    public let schemaVersion: Int?
    public let records: Int?
    public let trashed: Int?
    public let versions: Int?
    public let imports: Int?
    public let folders: Int?
    public let problems: [String]
    public var isValid: Bool { problems.isEmpty }
}

extension RepositorySnapshots {
    /// Reads names written by `filename(reason:)`: SeqDeck-<reason>-<UTC timestamp>-<8 hex>.sqlite.
    static func parse(_ filename: String) -> (reason: String, date: Date)? {
        guard filename.range(of: "^SeqDeck-.+-[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}-[0-9]{3}Z-[0-9A-F]{8}\\.sqlite$",
                             options: .regularExpression) != nil else { return nil }
        let body = filename.dropFirst("SeqDeck-".count).dropLast("-XXXXXXXX.sqlite".count)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS'Z'"
        guard let date = formatter.date(from: String(body.suffix(24))) else { return nil }
        return (String(body.dropLast(25)), date)
    }
}

extension Repository {
    /// SeqDeck snapshots directly in `directory`, newest first. Other and empty files are ignored.
    public nonisolated static func backups(in directory: URL) throws -> [BackupFile] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
            .compactMap { url in
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true, (values.fileSize ?? 0) > 0,
                      let parsed = RepositorySnapshots.parse(url.lastPathComponent) else { return nil }
                return BackupFile(url: url, reason: parsed.reason, date: parsed.date)
            }
            .sorted { ($0.date, $0.url.lastPathComponent) > ($1.date, $1.url.lastPathComponent) }
    }

    /// The newest deliberate backup (reason "backup") in this library's backup folder.
    /// Safety and pre-migration snapshots are listed by `backups(in:)` but do not count.
    public nonisolated func latestBackup() throws -> BackupFile? {
        try Self.backups(in: backupDirectory).first { $0.reason == "backup" }
    }

    /// True when the newest backup is older than `interval`, there is none, or the
    /// backup folder cannot be read. Age only: unchanged libraries are not detected.
    public nonisolated func needsBackup(olderThan interval: TimeInterval = 24 * 60 * 60, now: Date = Date()) -> Bool {
        guard let latest = try? latestBackup() else { return true }
        return now.timeIntervalSince(latest.date) > interval
    }

    /// All windows share this check. Scratchpad and Trash records still need a backup.
    public func backUpOnQuitIfNeeded() throws -> URL? {
        guard needsBackup() else { return nil }
        let contents = try db.query("SELECT 1 WHERE EXISTS (SELECT 1 FROM records) OR EXISTS (SELECT 1 FROM folders)")
        return contents.isEmpty ? nil : try backup()
    }

    /// Checks a backup without changing it. One read of the file yields a private copy
    /// and its SHA-256; only the copy is opened by SQLite, so no journal, WAL or lock
    /// file is created beside the original. The copy gets SQLite's integrity check, the
    /// schema and payload validation used by restore and, for an older schema, the
    /// private upgrade restore would perform. Runs off the repository actor. Throws only
    /// when the source is the active repository or has a journal/WAL, cannot be read,
    /// or the private copy cannot be written.
    public nonisolated func verifyBackup(at url: URL) async throws -> BackupVerification {
        try BackupVerifier.verify(url, activeDatabase: databaseURL)
    }
}

enum BackupVerifier {
    static func verify(_ url: URL, activeDatabase: URL) throws -> BackupVerification {
        let fm = FileManager.default
        let source = url.standardizedFileURL.resolvingSymlinksInPath()
        let active = activeDatabase.standardizedFileURL.resolvingSymlinksInPath()
        // Reject live inputs before reading or copying any database bytes. File identity
        // also catches a hard link to the active database under a different filename.
        guard source != active else {
            throw SeqDeckError.message("This is the active repository, not a backup.")
        }
        let sourceAttributes = try fm.attributesOfItem(atPath: source.path)
        if let activeAttributes = try? fm.attributesOfItem(atPath: active.path),
           let sourceDevice = sourceAttributes[.systemNumber] as? NSNumber,
           let sourceInode = sourceAttributes[.systemFileNumber] as? NSNumber,
           sourceDevice == activeAttributes[.systemNumber] as? NSNumber,
           sourceInode == activeAttributes[.systemFileNumber] as? NSNumber {
            throw SeqDeckError.message("This is the active repository, not a backup.")
        }
        for suffix in ["-wal", "-journal"] where fm.fileExists(atPath: source.path + suffix) {
            throw SeqDeckError.message("A SQLite \(suffix) file lies beside this file. Choose a closed SeqDeck backup without a journal or WAL.")
        }
        let staging = fm.temporaryDirectory.appendingPathComponent("SeqDeckVerify-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("candidate.sqlite")
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard fm.createFile(atPath: copy.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw SeqDeckError.message("SeqDeck could not create a private copy for verification.")
        }
        let output = try FileHandle(forWritingTo: copy)
        var hasher = SHA256(), bytes = 0, header = Data()
        do {
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
                try output.write(contentsOf: chunk)
                if header.count < 16 { header += chunk.prefix(16 - header.count) }
                bytes += chunk.count
            }
            try output.close()
        } catch { try? output.close(); throw error }
        let sha256 = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        var problems = [String](), version: Int?, counts = [String: Int]()
        func report() -> BackupVerification {
            BackupVerification(url: url, bytes: bytes, sha256: sha256, date: RepositorySnapshots.parse(url.lastPathComponent)?.date,
                               schemaVersion: version, records: counts["records"], trashed: counts["trashed"], versions: counts["versions"],
                               imports: counts["imports"], folders: counts["folders"], problems: problems)
        }
        guard header == Data("SQLite format 3\u{0}".utf8) else {
            problems.append("This file is not a SQLite database.")
            return report()
        }
        do {
            let db = try SQLite(path: copy.path, mode: .snapshot)
            let integrity = try db.query("PRAGMA integrity_check").map { $0.string("integrity_check") }
            guard integrity == ["ok"] else {
                problems.append("SQLite integrity checking failed: " + integrity.prefix(3).joined(separator: "; "))
                return report()
            }
            let found = try db.query("PRAGMA user_version").first?.int("user_version") ?? 0
            version = found
            guard found > 0 else { problems.append("This SQLite file is not a SeqDeck repository."); return report() }
            guard found <= Repository.schemaVersion else {
                problems.append("This backup uses schema \(found) from a newer SeqDeck; this SeqDeck supports schema \(Repository.schemaVersion).")
                return report()
            }
            try RepositorySnapshots.validate(db)
            var queries: [(String, String)] = [("records", "records"), ("trashed", "records WHERE deleted_at IS NOT NULL"), ("imports", "imports"), ("folders", "folders")]
            if found >= 3 { queries.append(("versions", "record_versions")) }
            for (key, table) in queries { counts[key] = try db.query("SELECT count(*) AS n FROM " + table).first?.int("n") }
            if found < Repository.schemaVersion { try RepositorySnapshots.upgradePrivateCopy(at: copy) }
        } catch {
            problems.append(error.localizedDescription)
        }
        return report()
    }
}
