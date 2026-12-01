import Foundation
import CryptoKit

/// Private, explicit migration gate. Every existing-version upgrade gets a
/// completed snapshot before the transaction starts. Released schemas are validated before and inside the migration transaction.
enum Migrations {
    /// Steps listed in `foreignKeysOff` rebuild tables, so the whole upgrade runs in a
    /// foreign-key window: `PRAGMA foreign_keys` is a no-op inside a transaction, so it is
    /// turned off before BEGIN IMMEDIATE. Validation inside the transaction includes
    /// `foreign_key_check`, so no violation can commit, and enforcement is restored and
    /// verified after COMMIT or ROLLBACK; if it cannot be, the repository does not open.
    static func apply(_ db: SQLite, current: Int, target: Int, backupDirectory: URL,
                      steps: [Int: (SQLite) throws -> Void], foreignKeysOff: Set<Int> = RepositorySchema.foreignKeysOff) throws {
        guard current >= 0, current <= target else { throw SeqDeckError.message("Unsupported repository schema \(current).") }
        guard current < target else { return }
        for version in (current + 1)...target {
            guard steps[version] != nil else { throw SeqDeckError.message("Missing migration for schema \(version).") }
        }
        if current == 0 {
            guard try db.query("SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'").isEmpty else {
                throw SeqDeckError.message("Unrecognized unversioned database. SeqDeck has not modified its contents.")
            }
        } else {
            _ = try RepositorySnapshots.write(db, directory: backupDirectory, reason: "pre-migration-v\(current)", validateContents: false)
        }
        if current > 0 { try RepositorySnapshots.validate(db) }
        let window = !foreignKeysOff.isDisjoint(with: (current + 1)...target)
        // The system SQLite on macOS defaults to legacy ALTER TABLE; a rebuild needs the
        // modern, documented rename, so the window selects it and restores the setting after.
        let legacy = try db.query("PRAGMA legacy_alter_table").first?.int("legacy_alter_table") ?? 0
        if window {
            try db.execute("PRAGMA legacy_alter_table = OFF")
            try db.execute("PRAGMA foreign_keys = OFF")
            guard try db.query("PRAGMA legacy_alter_table").first?.int("legacy_alter_table") == 0,
                  try db.query("PRAGMA foreign_keys").first?.int("foreign_keys") == 0 else {
                try? db.execute("PRAGMA foreign_keys = ON")
                try? db.execute("PRAGMA legacy_alter_table = \(legacy)")
                throw SeqDeckError.message("SQLite could not enter the upgrade's foreign-key window. SeqDeck has not modified its contents.")
            }
        }
        var failure: Error?
        do {
            try db.transaction {
                for version in (current + 1)...target {
                    try steps[version]!(db)
                    try db.execute("PRAGMA user_version = \(version)")
                }
                try RepositorySnapshots.validate(db)
            }
        } catch { failure = error }
        if window {
            try? db.execute("PRAGMA legacy_alter_table = \(legacy)")
            try? db.execute("PRAGMA foreign_keys = ON")
            guard try db.query("PRAGMA foreign_keys").first?.int("foreign_keys") == 1 else {
                throw SeqDeckError.message("SQLite foreign-key enforcement could not be restored after the upgrade. The repository was not opened.")
            }
        }
        if let failure { throw failure }
    }
}

enum RepositorySnapshots {
    static func sameBytes(_ left: URL, _ right: URL) throws -> Bool {
        let a = try FileHandle(forReadingFrom: left), b = try FileHandle(forReadingFrom: right)
        defer { try? a.close(); try? b.close() }
        while true {
            let first = try a.read(upToCount: 1024 * 1024) ?? Data()
            let second = try b.read(upToCount: 1024 * 1024) ?? Data()
            if first != second { return false }
            if first.isEmpty { return true }
        }
    }
    static func filename(reason: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS'Z'"
        return "SeqDeck-\(reason)-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).sqlite"
    }

    /// Builds privately beside the destination, closes the self-contained SQLite
    /// file, and publishes with a no-overwrite move. A failed attempt never deletes
    /// an existing backup. Same-volume publication avoids a partial visible file.
    static func write(_ source: SQLite, directory: URL, reason: String, destination: URL? = nil, validateContents: Bool = true) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = destination ?? directory.appendingPathComponent(filename(reason: reason))
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw SeqDeckError.message("A file already exists at that backup destination. Choose a new filename; existing backups are never overwritten.")
        }
        let staging = directory.appendingPathComponent(".seqdeck-snapshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedURL = staging.appendingPathComponent("snapshot.sqlite")
        // Scope the connection so all handles are closed before publication.
        try create(source, at: stagedURL, validateContents: validateContents)
        try FileManager.default.moveItem(at: stagedURL, to: destination)
        return destination
    }

    private static func create(_ source: SQLite, at url: URL, validateContents: Bool) throws {
        let snapshot = try SQLite(path: url.path, mode: .snapshot)
        try source.copyContents(to: snapshot)
        // A backup from WAL may carry its persistent journal-mode flag. Converting
        // the private snapshot makes the published file standalone, with no WAL.
        try snapshot.execute("PRAGMA journal_mode = DELETE")
        if validateContents { try validate(snapshot) }
        else { try checkIntegrity(snapshot) }
    }

    /// Full validation of a repository or backup at any supported schema, including the replay
    /// of every schema 4 DNA-changing version (`DNAReplay`).
    static func validate(_ db: SQLite) throws {
        let version = try db.query("PRAGMA user_version").first?.int("user_version") ?? 0
        let applicationID = try db.query("PRAGMA application_id").first?.int("application_id") ?? 0
        guard applicationID != ShareBundle.applicationID else { throw ShareBundle.notARepository }
        guard applicationID == (version >= 4 ? RepositorySchema.applicationID : 0) else {
            throw SeqDeckError.message("This file is not a SeqDeck repository or backup (application ID \(applicationID)).")
        }
        guard (1...Repository.schemaVersion).contains(version) else {
            throw SeqDeckError.message("Unsupported backup schema \(version). This SeqDeck supports schema \(Repository.schemaVersion).")
        }
        try checkIntegrity(db)
        guard try db.query("PRAGMA foreign_key_check").isEmpty else {
            throw SeqDeckError.message("The backup has broken references.")
        }
        // Verify the actual released DDL, including constraints and indexes. Reject
        // extra triggers/views and unrelated databases that just set user_version.
        let expected = try SQLite(path: ":memory:", mode: .snapshot)
        try RepositorySchema.createV1(expected)
        if version >= 2 { try RepositorySchema.migrateToV2(expected) }
        if version >= 3 { try RepositorySchema.createV3(expected) }
        if version >= 4 {
            try expected.execute("PRAGMA foreign_keys = OFF")
            try expected.execute("PRAGMA legacy_alter_table = OFF")
            try RepositorySchema.createV4(expected)
        }
        guard try definitions(db) == definitions(expected) else {
            throw SeqDeckError.message("This file's schema is not a supported SeqDeck repository.")
        }
        let folderRows = try db.query("SELECT * FROM folders")
        var parents: [String: String] = [:]
        for row in folderRows {
            try validateLabel(row.string("name"))
            if let parent = row.optionalString("parent_id") { parents[row.string("id")] = parent }
        }
        let folderIDs = Set(folderRows.map { $0.string("id") })
        guard folderIDs.count == folderRows.count else { throw SeqDeckError.message("Duplicate folder identities in backup.") }
        for id in folderIDs {
            var ancestor: String? = id
            var visited = Set<String>()
            while let current = ancestor {
                guard folderIDs.contains(current), visited.insert(current).inserted else {
                    throw SeqDeckError.message("Invalid folder hierarchy in backup.")
                }
                ancestor = parents[current]
            }
        }
        // Iterate payloads individually so validation does not materialize the
        // entire repository's DNA and original source blobs at once.
        let imports = try db.query("SELECT id FROM imports")
        let importIDs = Set(imports.map { $0.string("id") })
        guard imports.count == importIDs.count else { throw SeqDeckError.message("Duplicate import identities.") }
        for id in importIDs {
            let row = try db.query("SELECT original_bytes, sha256 FROM imports WHERE id = ?", [.text(id)])[0]
            guard case .blob(let data) = row["original_bytes"], Repository.digest(data) == row.string("sha256") else {
                throw SeqDeckError.message("Original source checksum failed in backup.")
            }
        }
        let records = try db.query("SELECT id FROM records")
        let recordIDs = Set(records.map { $0.string("id") })
        guard records.count == recordIDs.count else { throw SeqDeckError.message("Duplicate record identities.") }
        let alphabet = Set("ACGTRYSWKMBDHVN".utf8)
        for id in recordIDs {
            let row = try db.query("SELECT * FROM records WHERE id = ?", [.text(id)])[0]
            let dna = row.string("bases")
            if version >= 2 {
                _ = try Repository.loadFeatures(db, recordID: id, length: dna.count)
                _ = try Repository.loadMetadata(db, recordID: id)
            }
            try validateLabel(row.string("name"))
            guard !dna.isEmpty, dna.utf8.allSatisfy({ alphabet.contains($0) }),
                  dna.utf8.count == row.int("length"), Repository.digest(Data(dna.utf8)) == row.string("sha256"),
                  importIDs.contains(row.string("import_id")),
                  row.optionalString("folder_id").map({ folderIDs.contains($0) }) ?? true,
                  ["unknown", "linear", "circular"].contains(row.string("topology")) else {
                throw SeqDeckError.message("Invalid sequence, checksum or references in backup.")
            }
        }
        if version >= 3 {
            guard try db.query("SELECT count(*) AS n FROM record_heads").first?.int("n") == recordIDs.count else {
                throw SeqDeckError.message("Every managed record must have one current version.")
            }
            for id in recordIDs { try VersionStorage.validateHistory(db, recordID: id, schema: version) }
        }
        if version >= 4 { try VersionOperations.validateLibrary(db) }
    }

    /// The candidate pipeline of every backup reader (restore, selective restore): open the
    /// selected file read-only, freeze it through the backup API into private `staging`, then
    /// privately upgrade and fully validate the frozen copy. The selected file is never written
    /// or migrated in place. Returns the frozen copy and the schema it had before the upgrade.
    /// With `checksum`, also returns the SHA-256 of exactly the bytes that were frozen.
    static func frozenCandidate(_ candidate: URL, in staging: URL, checksum: Bool = false) throws -> (url: URL, schema: Int, sha256: String?) {
        let freeze = { (source: SQLite) in try write(source, directory: staging, reason: "candidate") }
        let (frozenURL, sha256): (URL, String?)
        if checksum {
            (frozenURL, sha256) = try checksummed(candidate) { source in
                try requireStandalone(source)
                return try freeze(source)
            }
        } else {
            (frozenURL, sha256) = (try freeze(SQLite(path: candidate.path, mode: .readOnly)), nil)
        }
        let schema = try SQLite(path: frozenURL.path, mode: .readOnly).query("PRAGMA user_version").first?.int("user_version") ?? 0
        try upgradePrivateCopy(at: frozenURL)
        return (frozenURL, schema, sha256)
    }

    /// A private directory for frozen copies, removed by the caller.
    static func privateStaging(_ prefix: String) throws -> URL {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return staging
    }

    /// SHA-256 of a file's bytes, read in bounded chunks.
    static func fileSHA256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Preview checksums identify a standalone file. A WAL can change the snapshot while the
    /// main file's checksum stays the same.
    static func requireStandalone(_ db: SQLite) throws {
        guard try db.query("PRAGMA journal_mode").first?.string("journal_mode") == "delete" else {
            throw SeqDeckError.message("This file needs a standalone SQLite snapshot. Choose a backup or bundle created by SeqDeck.")
        }
    }

    /// Runs the freeze on a locked source between two checksums of the standalone file.
    static func checksummed<T>(_ file: URL, _ read: (SQLite) throws -> T) throws -> (T, String) {
        let before = try fileSHA256(file)
        let source = try SQLite(path: file.path, mode: .readOnly)
        return try source.readSnapshot {
            // BEGIN DEFERRED acquires its SQLite read lock on the first database read.
            _ = try source.query("SELECT 1 FROM sqlite_master LIMIT 1")
            let result = try read(source)
            guard try fileSHA256(file) == before else {
                throw SeqDeckError.message("The file changed while SeqDeck was reading it. Try again when nothing else is writing it; nothing was changed.")
            }
            return (result, before)
        }
    }

    /// Every schema object with whitespace-normalized SQL, for exact DDL comparison.
    static func definitions(_ connection: SQLite) throws -> [String] {
        try connection.query("SELECT type, name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name").map {
            $0.string("type") + ":" + $0.string("name") + ":" + $0.string("sql").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
    }

    static func upgradePrivateCopy(at url: URL) throws {
        let db = try SQLite(path: url.path, mode: .snapshot)
        let version = try db.query("PRAGMA user_version")[0].int("user_version")
        try Migrations.apply(db, current: version, target: Repository.schemaVersion,
                             backupDirectory: url.deletingLastPathComponent().appendingPathComponent("MigrationBackups"),
                             steps: RepositorySchema.migrations)
        try validate(db)
        try db.execute("PRAGMA journal_mode = DELETE")
    }

    private static func checkIntegrity(_ db: SQLite) throws {
        let integrity = try db.query("PRAGMA integrity_check")
        guard integrity.count == 1, integrity.first?.string("integrity_check") == "ok" else {
            throw SeqDeckError.message("SQLite integrity checking failed. The current repository was not replaced.")
        }
    }

    private static func validateLabel(_ label: String) throws {
        guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !label.contains("\0") else {
            throw SeqDeckError.message("Invalid name in backup.")
        }
    }
}

extension Repository {
    public nonisolated static func backupFilename() -> String { RepositorySnapshots.filename(reason: "backup") }

    @discardableResult public func backup(to destination: URL? = nil) throws -> URL {
        try RepositorySnapshots.write(db, directory: destination?.deletingLastPathComponent() ?? backupDirectory,
                                      reason: "backup", destination: destination)
    }

    /// Validate a private immutable snapshot of the candidate, then preserve the
    /// current repository before SQLite atomically replaces its pages. On a failed
    /// transfer SQLite rolls back; the safety snapshot is also retained.
    @discardableResult public func restore(from candidate: URL) throws -> URL {
        invalidateContentHistory()
        guard candidate.standardizedFileURL.resolvingSymlinksInPath() != databaseURL.resolvingSymlinksInPath() else {
            throw SeqDeckError.message("Choose a backup file, not the active repository.")
        }
        let staging = try RepositorySnapshots.privateStaging("SeqDeckRestore")
        defer { try? FileManager.default.removeItem(at: staging) }
        let frozen = try SQLite(path: RepositorySnapshots.frozenCandidate(candidate, in: staging).url.path, mode: .readOnly)
        let safety = try RepositorySnapshots.write(db, directory: backupDirectory, reason: "before-restore", validateContents: false)
        do { try frozen.copyContents(to: db) }
        catch {
            throw SeqDeckError.message("Restore failed; SQLite rolled back the replacement. Safety backup: \(safety.path). \(error.localizedDescription)")
        }
        return safety
    }

    /// Emergency path for a closed repository which could not be opened. The raw
    /// database and its sidecars are kept together as evidence; they are never
    /// treated as a SQLite backup or silently discarded.
    public nonisolated static func recoverUnopened(at databaseURL: URL, from candidate: URL) throws -> (Repository, URL?) {
        let fm = FileManager.default
        let active = databaseURL.standardizedFileURL
        guard candidate.standardizedFileURL.resolvingSymlinksInPath() != active.resolvingSymlinksInPath() else {
            throw SeqDeckError.message("Choose a backup file, not the active repository.")
        }
        // SQLite follows a database link and uses the sidecars beside its destination.
        var linked: String?
        var entry = stat()
        let missing = lstat(active.path, &entry) != 0, code = errno
        if missing, code != ENOENT, code != ENOTDIR {
            throw SeqDeckError.message("The repository file at \(active.path) could not be checked: \(String(cString: strerror(code))). Recovery was stopped and nothing was changed.")
        }
        if !missing, entry.st_mode & S_IFMT == S_IFLNK {
            let target = linkTarget(active.path)
            // The kernel's own resolution, which SQLite opens within its link limit, must reach the same file.
            var opened = stat(), found = stat()
            guard target.regular, stat(active.path, &opened) == 0, lstat(target.path, &found) == 0,
                  opened.st_dev == found.st_dev, opened.st_ino == found.st_ino else {
                throw SeqDeckError.message("The repository file at \(active.path) is a symbolic link to \(target.path), which is missing, can't be reached or is not a regular file. Recovery was stopped and nothing was changed; check where the link leads and its permissions.")
            }
            linked = target.path
        }
        let parent = active.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".seqdeck-recovery-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        // Freeze and fully validate before any active file is touched.
        let source = try SQLite(path: candidate.path, mode: .readOnly)
        let frozenURL = try RepositorySnapshots.write(source, directory: staging, reason: "recovery")
        try RepositorySnapshots.upgradePrivateCopy(at: frozenURL)
        let files = [active, URL(fileURLWithPath: active.path + "-wal"), URL(fileURLWithPath: active.path + "-shm")]
        let present = files.filter { fm.fileExists(atPath: $0.path) }
        var evidence: URL?
        if !present.isEmpty {
            let directory = parent.appendingPathComponent("Backups", isDirectory: true)
                .appendingPathComponent("SeqDeck-damaged-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            do {
                if let destination = linked {
                    // The link entry itself; then, as regular files, the bytes SQLite used through it and
                    // the strays moved aside beside it, apart so that equal names never collide.
                    let saved = directory.appendingPathComponent("link", isDirectory: true)
                    let resolved = directory.appendingPathComponent("destination", isDirectory: true)
                    for folder in [saved, resolved] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
                    try fm.copyItem(at: active, to: saved.appendingPathComponent(active.lastPathComponent))
                    var copies = present.filter { $0 != active }.map { ($0.path, saved.appendingPathComponent($0.lastPathComponent)) }
                    let name = (destination as NSString).lastPathComponent
                    for suffix in ["", "-wal", "-shm"] where try entryExists(destination + suffix) {
                        copies.append((destination + suffix, resolved.appendingPathComponent(name + suffix)))
                    }
                    let sources = try copies.map { path, copied in
                        // Checked before anything opens it: reading a FIFO, say, could block.
                        let target = linkTarget(path)
                        guard target.regular else { throw SeqDeckError.message("\(path) is not a readable regular file.") }
                        return (URL(fileURLWithPath: target.path), copied)
                    }
                    for (source, copied) in sources { try fm.copyItem(at: source, to: copied) }
                    guard try fm.destinationOfSymbolicLink(atPath: saved.appendingPathComponent(active.lastPathComponent).path)
                            == fm.destinationOfSymbolicLink(atPath: active.path),
                          try sources.allSatisfy({ try RepositorySnapshots.sameBytes($0, $1) }) else {
                        throw SeqDeckError.message("The damaged repository could not be copied safely.")
                    }
                } else {
                    for file in present { try fm.copyItem(at: file, to: directory.appendingPathComponent(file.lastPathComponent)) }
                    // A second read detects an incomplete or unreadable evidence copy.
                    for file in present {
                        let copied = directory.appendingPathComponent(file.lastPathComponent)
                        guard try RepositorySnapshots.sameBytes(file, copied) else {
                            throw SeqDeckError.message("The damaged repository could not be copied safely.")
                        }
                    }
                }
                evidence = directory
            } catch {
                throw SeqDeckError.message("The damaged repository could not be copied safely; restore was stopped. \(error.localizedDescription)")
            }
        }
        var moved: [(URL, URL)] = []
        var installed = false
        do {
            for file in present {
                let held = staging.appendingPathComponent(file.lastPathComponent)
                try fm.moveItem(at: file, to: held)
                moved.append((held, file))
            }
            try fm.moveItem(at: frozenURL, to: active)
            installed = true
            // Repository opening verifies the installed snapshot, including its
            // schema and payloads, before the recovery UI is dismissed.
            return (try Repository(url: active), evidence)
        } catch {
            if installed { try? fm.removeItem(at: active) }
            for (held, original) in moved.reversed() { try? fm.moveItem(at: held, to: original) }
            throw SeqDeckError.message("Recovery could not finish. The damaged files remain in \(evidence?.path ?? "their original location"). \(error.localizedDescription)")
        }
    }

    /// Where `path` leads through at most 32 symbolic links, a relative one read from the folder
    /// holding it, and whether that is a regular file. Only `readlink` and `lstat` run; nothing is opened.
    private static func linkTarget(_ path: String) -> (path: String, regular: Bool) {
        var current = path
        for _ in 0...32 {
            guard let text = try? FileManager.default.destinationOfSymbolicLink(atPath: current) else {
                var info = stat()
                return (current, lstat(current, &info) == 0 && info.st_mode & S_IFMT == S_IFREG)
            }
            current = text.hasPrefix("/") ? text : (current as NSString).deletingLastPathComponent + "/" + text
        }
        return (current, false)
    }

    /// Whether anything, even a link that leads nowhere, is at `path` (`lstat`). Only its absence is false.
    private static func entryExists(_ path: String) throws -> Bool {
        var info = stat()
        guard lstat(path, &info) != 0 else { return true }
        let code = errno
        guard code == ENOENT || code == ENOTDIR else {
            throw SeqDeckError.message("\(path) could not be checked: \(String(cString: strerror(code))).")
        }
        return false
    }
}
